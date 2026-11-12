import Foundation
import XCTest
@testable import Doppiko

final class ResponseTransportRetryTests: XCTestCase {
    private static let input: [[String: Any]] = [["role": "user", "content": "Hi"]]
    private static var completed: [String: Any] {
        ["id": "response_fixture", "status": "completed", "usage": ["input_tokens": 100, "output_tokens": 10],
         "output": [["type": "message", "status": "completed", "content": [["type": "output_text", "text": "Hello."]]]]]
    }

    @MainActor
    private func withClient(steps: [RetryFixtureProtocol.Step],
                            body: @MainActor (OpenAIClient, BudgetLedger) async throws -> Void) async throws {
        let suite = "ResponseTransportRetryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let keys = ["doppiko.lastTransportError", "doppiko.lastResponseMetadata", "doppiko.lastAPIError", "doppiko.lastSTTStream"]
        var saved: [String: Any] = [:]
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key) }
        RetryFixtureProtocol.configure(steps)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RetryFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: suite)
            for key in keys {
                if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "test-key" }, session: session)
        try await body(client, ledger)
    }

    @MainActor
    func testOneConnectionLossRetriesAndRetainsFirstAmbiguousChargeAlongsideActualUsage() async throws {
        try await withClient(steps: [.failure(.networkConnectionLost), .json(Self.completed)]) { client, ledger in
            let estimate = OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: "")
            let reply = try await client.respond(input: Self.input)
            XCTAssertEqual(reply.text, "Hello.")
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 2)
            XCTAssertEqual(ledger.estimatedSpent, estimate + reply.usage.estimatedCost, accuracy: 0.0000001)
            let diagnostic = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "doppiko.lastTransportError"))
            XCTAssertEqual(diagnostic["category"] as? String, "network_connection_lost")
            XCTAssertEqual(diagnostic["endpoint"] as? String, "responses")
            XCTAssertEqual(Set(diagnostic.keys), ["endpoint", "category", "code", "attempt", "time"])
            XCTAssertEqual(diagnostic["code"] as? Int, URLError.networkConnectionLost.rawValue)
        }
    }

    @MainActor
    func testSecondConnectionLossStopsAtTwoAttemptsAndKeepsBothReserves() async throws {
        try await withClient(steps: [.failure(.networkConnectionLost), .failure(.networkConnectionLost), .json(Self.completed)]) { client, ledger in
            let estimate = OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: "")
            do { _ = try await client.respond(input: Self.input); XCTFail("Second transport failure must stop") }
            catch { XCTAssertEqual((error as NSError).code, URLError.networkConnectionLost.rawValue) }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 2)
            XCTAssertEqual(ledger.estimatedSpent, estimate * 2, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testCancellationDuringBackoffRefundsOnlyTheUnusedRetryReserve() async throws {
        try await withClient(steps: [.failure(.networkConnectionLost), .json(Self.completed)]) { client, ledger in
            let reconnecting = self.expectation(description: "retry backoff started")
            client.onStatus = { _ in reconnecting.fulfill() }
            let operation = Task { try await client.respond(input: Self.input) }
            await self.fulfillment(of: [reconnecting], timeout: 1)
            operation.cancel()
            do { _ = try await operation.value; XCTFail("Cancellation must stop the retry") }
            catch { }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
            let estimate = OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: "")
            XCTAssertEqual(ledger.estimatedSpent, estimate, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testRetryCannotExceedTheUnchangedTaskBudget() async throws {
        try await withClient(steps: [.failure(.networkConnectionLost), .json(Self.completed)]) { client, ledger in
            ledger.taskLimitEnabled = true
            let estimate = OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: "")
            let previous = try ledger.reserve(0.05 - estimate * 1.5)
            ledger.settle(previous, actual: previous.amount)
            do { _ = try await client.respond(input: Self.input); XCTFail("Retry reserve must be rejected") }
            catch {
                switch error { case OpenAIError.budget: break; default: XCTFail("Expected budget rejection") }
            }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
            XCTAssertEqual(ledger.estimatedSpent, previous.amount + estimate, accuracy: 0.0000001)
            XCTAssertEqual(ledger.taskLimit, 0.05)
        }
    }

    @MainActor
    func testBuiltInToolsAndOtherTransportErrorsAreNotReplayed() async throws {
        try await withClient(steps: [.failure(.networkConnectionLost), .json(Self.completed)]) { client, _ in
            do { _ = try await client.respond(input: Self.input, tools: [["type": "image_generation"]]); XCTFail("Built-in request must not retry") }
            catch { }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
        }
        try await withClient(steps: [.failure(.timedOut), .json(Self.completed)]) { client, _ in
            do { _ = try await client.respond(input: Self.input); XCTFail("Other errors must not retry") }
            catch { }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
        }
    }

    @MainActor
    func testReturnedMalformedToolCallIsNeverRetried() async throws {
        var bad = Self.completed
        bad["output"] = [["type": "function_call", "name": "desktop_action", "call_id": "call_fixture", "arguments": "{\"action\":"]]
        try await withClient(steps: [.json(bad), .json(Self.completed)]) { client, ledger in
            do { _ = try await client.respond(input: Self.input); XCTFail("Malformed call must fail") }
            catch {
                switch error { case OpenAIError.invalidToolArguments: break; default: XCTFail("Expected safe parse failure") }
            }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
            XCTAssertEqual(ledger.estimatedSpent, AIUsage(json: ["input_tokens": 100, "output_tokens": 10]).estimatedCost, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testShortUploadedTranscriptionRetriesOnceAndDeliversOneAuthoritativeJSONCallback() async throws {
        try await withClient(steps: [.failure(.networkConnectionLost), .json(["text": " recognized "])]) { client, ledger in
            var previews: [String] = []
            let text = try await client.transcribe(data: Data([0, 1, 2]), durationSeconds: 1, onTranscript: { previews.append($0) })
            XCTAssertEqual(text, "recognized")
            XCTAssertEqual(previews, ["recognized"])
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 2)
            XCTAssertEqual(RetryFixtureProtocol.acceptHeaders, ["", ""])
            XCTAssertEqual(ledger.estimatedSpent, 0.00015, accuracy: 0.0000001)
            let metadata = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "doppiko.lastSTTStream"))
            XCTAssertEqual(metadata["phase"] as? String, "completed")
            XCTAssertEqual(metadata["httpstatus"] as? Int, 200)
            XCTAssertEqual(metadata["attempt"] as? Int, 2)
            XCTAssertEqual(metadata["complete"] as? Bool, true)
        }
    }

    @MainActor
    func testRecordingLongerThanAMinuteUsesStreamingTranscriptionAndActualDurationCost() async throws {
        try await withClient(steps: [.json(["text": "Full long instruction"])]) { client, ledger in
            var previews: [String] = []
            let text = try await client.transcribe(data: Data([0, 1, 2]), fileName: "voice.m4a", durationSeconds: 125,
                                                   onTranscript: { previews.append($0) })
            XCTAssertEqual(text, "Full long instruction")
            XCTAssertEqual(previews, ["Full long instruction"])
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
            XCTAssertEqual(RetryFixtureProtocol.acceptHeaders, ["text/event-stream"])
            XCTAssertEqual(ledger.estimatedSpent, 125.0 / 60 * 0.0045, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testLongRecordingsStillRespectTheTaskBudgetBeforeUploading() async throws {
        try await withClient(steps: []) { client, ledger in
            ledger.taskLimitEnabled = true
            do {
                _ = try await client.transcribe(data: Data([0, 1, 2]), durationSeconds: 1000)
                XCTFail("An expensive recording must not bypass the task budget")
            } catch OpenAIError.budget { }
            catch { XCTFail("Expected budget error") }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 0)
            XCTAssertEqual(ledger.estimatedSpent, 0)
        }
    }

    @MainActor
    func testInvalidAudioMetadataAndOversizedFilesRemainLocalErrors() async throws {
        try await withClient(steps: []) { client, _ in
            for duration in [-1.0, Double.infinity, Double.nan] {
                do {
                    _ = try await client.transcribe(data: Data([0, 1, 2]), durationSeconds: duration)
                    XCTFail("Invalid duration must be rejected")
                } catch OpenAIError.inputLimit { }
                catch { XCTFail("Expected input limit error") }
            }
            do {
                _ = try await client.transcribe(data: Data(repeating: 0, count: 8_000_001), durationSeconds: 125)
                XCTFail("The file size guard must remain in force")
            } catch OpenAIError.inputLimit { }
            catch { XCTFail("Expected input limit error") }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 0)
        }
    }

    @MainActor
    func testTranscriptionConnectionLossCannotRetryMoreThanOnce() async throws {
        try await withClient(steps: [.failure(.networkConnectionLost), .failure(.networkConnectionLost), .json(["text": "unused"])]) { client, ledger in
            do { _ = try await client.transcribe(data: Data([0, 1, 2]), durationSeconds: 1); XCTFail("Second loss must stop") }
            catch { }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 2)
            XCTAssertEqual(ledger.estimatedSpent, 0.00015, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testTranscriptionTLSFailureResetsStaleSuccessAndIsNeverReplayed() async throws {
        try await withClient(steps: [.failure(.secureConnectionFailed), .json(["text": "unused"])]) { client, _ in
            UserDefaults.standard.set(["complete": true, "phase": "completed", "time": 0, "events": 99], forKey: "doppiko.lastSTTStream")
            do { _ = try await client.transcribe(data: Data([0, 1, 2]), durationSeconds: 1); XCTFail("TLS failure must stop") }
            catch { }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
            let metadata = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "doppiko.lastSTTStream"))
            XCTAssertEqual(metadata["phase"] as? String, "failed")
            XCTAssertEqual(metadata["complete"] as? Bool, false)
            XCTAssertEqual(metadata["events"] as? Int, 0)
            XCTAssertEqual(metadata["httpstatus"] as? Int, 0)
            XCTAssertEqual(metadata["errorCode"] as? Int, URLError.secureConnectionFailed.rawValue)
            XCTAssertGreaterThan(metadata["time"] as? Double ?? 0, 0)
            let transport = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "doppiko.lastTransportError"))
            XCTAssertEqual(transport["code"] as? Int, URLError.secureConnectionFailed.rawValue)
        }
    }

    @MainActor
    func testTranscriptionParseFailureIsNotReuploadedOrPublishedAsSpeech() async throws {
        try await withClient(steps: [.json(["unexpected": "no transcript"]), .json(["text": "unused"])]) { client, _ in
            var previews: [String] = []
            do { _ = try await client.transcribe(data: Data([0, 1, 2]), durationSeconds: 8, onTranscript: { previews.append($0) }); XCTFail("Missing transcript must stop") }
            catch { }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
            XCTAssertEqual(RetryFixtureProtocol.acceptHeaders, [""])
            XCTAssertTrue(previews.isEmpty)
        }
    }
}

private final class RetryFixtureProtocol: URLProtocol {
    enum Step { case failure(URLError.Code), json([String: Any]) }
    private static let lock = NSLock()
    private static var steps: [Step] = []
    private static var count = 0
    private static var accepts: [String] = []
    static var requestCount: Int { lock.withLock { count } }
    static var acceptHeaders: [String] { lock.withLock { accepts } }
    static func configure(_ values: [Step]) { lock.withLock { steps = values; count = 0; accepts = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let step = Self.lock.withLock { () -> Step in
            Self.count += 1
            Self.accepts.append(request.value(forHTTPHeaderField: "Accept") ?? "")
            return Self.steps.isEmpty ? .failure(.badServerResponse) : Self.steps.removeFirst()
        }
        switch step {
        case .failure(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .json(let json):
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                                        headerFields: ["Content-Type": "application/json"]),
                  let data = try? JSONSerialization.data(withJSONObject: json) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { }
}
