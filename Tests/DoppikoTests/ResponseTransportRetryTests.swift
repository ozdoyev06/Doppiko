import Foundation
import XCTest
@testable import Doppiko

final class ResponseTransportRetryTests: XCTestCase {
    private static let input: [[String: Any]] = [["role": "user", "content": "Hi"]]
    @MainActor private static var usesMiniTranscription: Bool {
        OpenAIClient.transcriptionModel.hasPrefix("gpt-4o-mini-transcribe")
    }
    @MainActor private static var transcriptionPerMinute: Double { usesMiniTranscription ? 0.003 : 0.0045 }
    private static let literalTranscriptionHint = "Doppiko, Доппико. Preserve the speaker’s language and literal words."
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
        let keys = ["doppiko.lastCommandRejection", "doppiko.lastTransportError", "doppiko.lastResponseMetadata", "doppiko.lastAPIError", "doppiko.lastSTTStream"]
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
    func testWebReasoningParameterRejectionKeepsOnlySafeDiagnosticsAndRefundsWithoutRetry() async throws {
        let privateContent = "PRIVATE_USER_TEXT_7F8C data:image/png;base64,PRIVATE_PIXELS sk-test-private-sentinel"
        let failure: [String: Any] = ["error": [
            "message": "The following tools cannot be used with reasoning.effort 'minimal': web_search. " + privateContent,
            "param": "tools", "type": "invalid_request_error", "code": "unsupported_value"
        ]]
        try await withClient(steps: [.http(400, failure), .json(Self.completed)]) { client, ledger in
            do {
                _ = try await client.respond(input: Self.input,
                    tools: [["type": "web_search", "search_context_size": "low"]], reasoningEffort: "minimal")
                XCTFail("A rejected parameter must stop without retrying the request")
            } catch OpenAIError.service(let status, let detail) {
                XCTAssertEqual(status, 400)
                XCTAssertEqual(detail, "OpenAI отклонил параметр: tools. Код: unsupported_value.")
            } catch { XCTFail("Expected the provider's HTTP 400 parameter rejection") }
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1, "A compatibility error must not trigger a second paid attempt")
            XCTAssertEqual(ledger.estimatedSpent, 0, accuracy: 0.0000001, "A definite HTTP rejection refunds the full request and search reserve")
            let metadata = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "doppiko.lastAPIError"))
            XCTAssertEqual(metadata["httpstatus"] as? Int, 400)
            XCTAssertEqual(metadata["compatibility"] as? String, "web_search_requires_reasoning")
            XCTAssertEqual(metadata["param"] as? String, "tools")
            XCTAssertEqual(metadata["type"] as? String, "invalid_request_error")
            XCTAssertEqual(metadata["code"] as? String, "unsupported_value")
            XCTAssertNil(metadata["message"])
            XCTAssertNil(metadata["body"])
            let stored = String(decoding: try JSONSerialization.data(withJSONObject: metadata), as: UTF8.self)
            for forbidden in ["PRIVATE_USER_TEXT_7F8C", "PRIVATE_PIXELS", "sk-test-private-sentinel", "data:image", "cannot be used"] {
                XCTAssertFalse(stored.contains(forbidden), "Diagnostics must classify the error without retaining the provider message")
            }
        }
    }

    @MainActor
    func testMalformedUnsolicitedToolCallWithoutOfferedToolsIsNeverRetried() async throws {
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
            XCTAssertEqual(ledger.estimatedSpent, 125.0 / 60 * Self.transcriptionPerMinute, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testUploadedMultipartUsesModelCompatibleMixedLanguageAndLiteralAppHints() async throws {
        try await withClient(steps: [.json(["text": "Открой Visual Studio Code"])]) { client, _ in
            let context = TranscriptionContext(preferredLanguages: ["ru-KZ", "en-US", "ru-RU"],
                                               foregroundApplication: "Visual Studio Code")
            let text = try await client.transcribe(data: Data([0, 1, 2]), fileName: "voice.m4a",
                                                    durationSeconds: 2, context: context)
            XCTAssertEqual(text, "Открой Visual Studio Code")
            let fields = try self.multipartFields()
            XCTAssertEqual(fields["model"], [OpenAIClient.transcriptionModel])
            if Self.usesMiniTranscription {
                XCTAssertEqual(fields["response_format"], ["json"])
                XCTAssertNil(fields["languages[]"])
                XCTAssertNil(fields["keywords[]"])
                XCTAssertEqual(fields["prompt"], [Self.literalTranscriptionHint + " Visual Studio Code"],
                               "Only literal brand and app hints may bias recognition; no invented command examples")
            } else {
                // Preserve the replacement model's contract after the mini shutdown.
                XCTAssertEqual(fields["languages[]"], ["ru", "en"])
                XCTAssertEqual(fields["keywords[]"], ["Visual Studio Code"])
                XCTAssertNil(fields["response_format"])
                XCTAssertNil(fields["prompt"])
            }
            XCTAssertNil(fields["language"])
            XCTAssertNil(fields["stream"])
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
        }
    }

    @MainActor
    func testStreamingMultipartSafelyOmitsUnknownLanguageAndUnsafeAppHints() async throws {
        try await withClient(steps: [.json(["text": "Original spoken words"])]) { client, _ in
            let context = TranscriptionContext(preferredLanguages: ["zz-ZZ", "not-a-language"],
                                               foregroundApplication: "Calculator\r\nkeywords[]=injected")
            var previews: [String] = []
            let text = try await client.transcribe(data: Data([0, 1, 2]), durationSeconds: 10,
                                                    context: context, onTranscript: { previews.append($0) })
            XCTAssertEqual(text, "Original spoken words")
            XCTAssertEqual(previews, [text])
            let fields = try self.multipartFields()
            XCTAssertEqual(fields["model"], [OpenAIClient.transcriptionModel])
            XCTAssertEqual(fields["stream"], ["true"])
            XCTAssertNil(fields["languages[]"])
            XCTAssertNil(fields["keywords[]"])
            XCTAssertNil(fields["language"])
            if Self.usesMiniTranscription {
                XCTAssertEqual(fields["response_format"], ["json"])
                XCTAssertEqual(fields["prompt"], [Self.literalTranscriptionHint],
                               "An unsafe app name must never enter the prompt")
            } else {
                XCTAssertNil(fields["response_format"])
                XCTAssertNil(fields["prompt"])
            }
            XCTAssertEqual(RetryFixtureProtocol.acceptHeaders, ["text/event-stream"])
            XCTAssertEqual(RetryFixtureProtocol.requestCount, 1)
        }
    }

    private func multipartFields() throws -> [String: [String]] {
        let captured = try XCTUnwrap(RetryFixtureProtocol.multipartRequests.first)
        let marker = "boundary="
        let range = try XCTUnwrap(captured.contentType.range(of: marker))
        let boundary = String(captured.contentType[range.upperBound...])
        XCTAssertFalse(boundary.isEmpty)
        var result: [String: [String]] = [:]
        for part in String(decoding: captured.body, as: UTF8.self).components(separatedBy: "--" + boundary) {
            guard let split = part.range(of: "\r\n\r\n") else { continue }
            let headers = String(part[..<split.lowerBound])
            guard let nameStart = headers.range(of: "name=\"") else { continue }
            let suffix = headers[nameStart.upperBound...]
            guard let end = suffix.firstIndex(of: "\"") else { continue }
            let name = String(suffix[..<end])
            if name == "file" { continue }
            var value = String(part[split.upperBound...])
            if value.hasSuffix("\r\n") { value.removeLast() } // CRLF is one Swift grapheme, two wire bytes.
            result[name, default: []].append(value)
        }
        return result
    }

    @MainActor
    func testLongRecordingsStillRespectTheTaskBudgetBeforeUploading() async throws {
        try await withClient(steps: []) { client, ledger in
            ledger.taskLimitEnabled = true
            let durationSeconds = 1200.0
            XCTAssertGreaterThan(durationSeconds / 60 * Self.transcriptionPerMinute, ledger.taskLimit)
            do {
                _ = try await client.transcribe(data: Data([0, 1, 2]), durationSeconds: durationSeconds)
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
    enum Step { case failure(URLError.Code), json([String: Any]), http(Int, [String: Any]) }
    struct MultipartRequest { let contentType: String; let body: Data }
    private static let lock = NSLock()
    private static var steps: [Step] = []
    private static var count = 0
    private static var accepts: [String] = []
    private static var capturedMultipart: [MultipartRequest] = []
    static var requestCount: Int { lock.withLock { count } }
    static var acceptHeaders: [String] { lock.withLock { accepts } }
    static var multipartRequests: [MultipartRequest] { lock.withLock { capturedMultipart } }
    static func configure(_ values: [Step]) {
        lock.withLock { steps = values; count = 0; accepts = []; capturedMultipart = [] }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
        let multipart = contentType.hasPrefix("multipart/form-data")
            ? MultipartRequest(contentType: contentType, body: Self.body(of: request)) : nil
        let step = Self.lock.withLock { () -> Step in
            Self.count += 1
            Self.accepts.append(request.value(forHTTPHeaderField: "Accept") ?? "")
            if let multipart { Self.capturedMultipart.append(multipart) }
            return Self.steps.isEmpty ? .failure(.badServerResponse) : Self.steps.removeFirst()
        }
        switch step {
        case .failure(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .json(let json): deliver(json, status: 200)
        case .http(let status, let json): deliver(json, status: status)
        }
    }
    private func deliver(_ json: [String: Any], status: Int) {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                                    headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONSerialization.data(withJSONObject: json) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 8_192)
        while result.count <= 9_000_000 {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }
    override func stopLoading() { }
}
