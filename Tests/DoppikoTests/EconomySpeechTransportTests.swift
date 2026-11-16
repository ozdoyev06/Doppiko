import Foundation
import XCTest
@testable import Doppiko

final class EconomySpeechTransportTests: XCTestCase {
    @MainActor
    func testPinnedMiniTTSStreamsPCMSettlesReportedUsageAndCachesPerVoice() async throws {
        let firstPCM = Data([0, 0, 1, 0])
        let secondPCM = Data([2, 0, 3, 0])
        let fixture = try EconomySpeechHTTPFixture(stubs: [
            .success(pcm: firstPCM), .success(pcm: secondPCM)
        ])
        defer { fixture.close() }
        let ledger = BudgetLedger(defaults: fixture.defaults)
        ledger.beginTask()
        let client = fixture.client(ledger: ledger)
        var streamed = Data()
        let wav = try await client.speech(text: "Ready.", voice: "cedar", onPCM: { streamed.append($0) })
        XCTAssertEqual(streamed, firstPCM)
        XCTAssertEqual(wav.count, 48)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.dropFirst(8).prefix(4), encoding: .ascii), "WAVE")
        XCTAssertEqual(Data(wav.dropFirst(44)), firstPCM)
        XCTAssertEqual(ledger.estimatedSpent, 0.0007362, accuracy: 0.0000000001)
        let request = try XCTUnwrap(fixture.script.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/audio/speech")
        XCTAssertEqual(request.accept, "text/event-stream")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(payload["model"] as? String, "gpt-4o-mini-tts-2025-12-15")
        XCTAssertEqual(payload["voice"] as? String, "cedar")
        XCTAssertEqual(payload["speed"] as? Double, 1)
        XCTAssertEqual(payload["instructions"] as? String, StableSpeechContract.instructions)
        XCTAssertEqual(payload["response_format"] as? String, "pcm")
        XCTAssertEqual(payload["stream_format"] as? String, "sse")
        XCTAssertEqual(payload["input"] as? String, "Ready.")

        let spent = ledger.estimatedSpent
        var cachedPCM = Data()
        let cached = try await client.speech(text: "Ready.", voice: " CEDAR \n", onPCM: { cachedPCM.append($0) })
        XCTAssertEqual(cached, wav)
        XCTAssertEqual(cachedPCM, firstPCM)
        XCTAssertEqual(fixture.script.requests.count, 1)
        XCTAssertEqual(ledger.estimatedSpent, spent)

        let otherVoice = try await client.speech(text: "Ready.", voice: "marin")
        XCTAssertEqual(Data(otherVoice.dropFirst(44)), secondPCM)
        XCTAssertEqual(fixture.script.requests.count, 2)
        XCTAssertEqual(ledger.estimatedSpent, 2 * 0.0007362, accuracy: 0.0000000001)
        let otherPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.script.requests[1].body) as? [String: Any])
        XCTAssertEqual(otherPayload["voice"] as? String, "marin")
        XCTAssertEqual(otherPayload["instructions"] as? String, payload["instructions"] as? String)
        XCTAssertEqual(otherPayload["speed"] as? Double, 1)
    }

    @MainActor
    func testHTTP400RefundsReservationAndDoesNotRetryOrDeliverAudio() async throws {
        let fixture = try EconomySpeechHTTPFixture(stubs: [
            .init(status: 400, contentType: "application/json", body: Data("{\"error\":{\"message\":\"Offline rejected speech fixture\",\"type\":\"invalid_request_error\"}}".utf8))
        ])
        defer { fixture.close() }
        let ledger = BudgetLedger(defaults: fixture.defaults)
        ledger.beginTask()
        let client = fixture.client(ledger: ledger)
        var delivered = Data()
        do {
            _ = try await client.speech(text: "Ready.", voice: "cedar", onPCM: { delivered.append($0) })
            XCTFail("A rejected request must not become a successful utterance")
        } catch { }
        XCTAssertEqual(fixture.script.requests.count, 1)
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertEqual(ledger.estimatedSpent, 0, accuracy: 0.0000000001)
        XCTAssertEqual(ledger.taskSpent, 0, accuracy: 0.0000000001)
    }

    @MainActor
    func testTruncatedSpeechKeepsReservationWithoutAutomaticReplayOrPartialCacheHit() async throws {
        let firstPCM = Data([0, 0, 1, 0])
        let freshPCM = Data([2, 0, 3, 0])
        let fixture = try EconomySpeechHTTPFixture(stubs: [
            .success(pcm: firstPCM, terminal: false), .success(pcm: freshPCM)
        ])
        defer { fixture.close() }
        let ledger = BudgetLedger(defaults: fixture.defaults)
        ledger.beginTask()
        let client = fixture.client(ledger: ledger)
        let reservation = StableSpeechContract(model: "gpt-4o-mini-tts-2025-12-15", voice: "cedar").reservation(for: "Ready.")
        var partial = Data()
        do {
            _ = try await client.speech(text: "Ready.", voice: "cedar", onPCM: { partial.append($0) })
            XCTFail("Missing speech.audio.done must fail even after PCM arrives")
        } catch { }
        XCTAssertEqual(partial, firstPCM)
        XCTAssertEqual(fixture.script.requests.count, 1, "The incomplete paid stream must not be regenerated automatically")
        XCTAssertEqual(ledger.estimatedSpent, reservation, accuracy: 0.0000000001)

        // Only this explicit new call may start another request. A partial WAV
        // must not have entered the success cache or replayed its old samples.
        var fresh = Data()
        let wav = try await client.speech(text: "Ready.", voice: "cedar", onPCM: { fresh.append($0) })
        XCTAssertEqual(fixture.script.requests.count, 2)
        XCTAssertEqual(fresh, freshPCM)
        XCTAssertEqual(Data(wav.dropFirst(44)), freshPCM)
        XCTAssertEqual(ledger.estimatedSpent, reservation + 0.0007362, accuracy: 0.0000000001)
    }

    @MainActor
    func testHTTPPreparationCreatesNoSocketRequestKeyReadOrCharge() async throws {
        let fixture = try EconomySpeechHTTPFixture(stubs: [])
        defer { fixture.close() }
        let ledger = BudgetLedger(defaults: fixture.defaults)
        var keyReads = 0
        var sockets = 0
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: fixture.defaults),
            keyProvider: { keyReads += 1; return "offline-test-key" }, speechTransport: .speechAPI,
            speechSocketFactory: { _ in sockets += 1; return ForbiddenEconomySpeechSocket() }, session: fixture.session)
        client.prepareSpeech()
        client.prepareSpeech()
        await Task.yield()
        client.cancelPreparedSpeech()
        XCTAssertFalse(client.isSpeechPrepared)
        XCTAssertFalse(client.isSpeechPreparationChecking)
        XCTAssertEqual(sockets, 0)
        XCTAssertEqual(keyReads, 0)
        XCTAssertTrue(fixture.script.requests.isEmpty)
        XCTAssertEqual(ledger.estimatedSpent, 0)
    }
}

private struct EconomySpeechStub {
    let status: Int
    let contentType: String
    let body: Data
    static func success(pcm: Data, terminal: Bool = true) -> Self {
        let delta: [String: Any] = ["type": "speech.audio.delta", "audio": pcm.base64EncodedString()]
        let done: [String: Any] = ["type": "speech.audio.done", "usage": ["input_tokens": 27, "output_tokens": 60]]
        func event(_ object: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return "data: " + String(decoding: data, as: UTF8.self) + "\n\n"
        }
        return .init(status: 200, contentType: "text/event-stream", body: Data((event(delta) + (terminal ? event(done) : "")).utf8))
    }
}

private final class EconomySpeechScript: @unchecked Sendable {
    struct Request {
        let method: String?
        let url: URL?
        let accept: String?
        let body: Data
    }
    private let lock = NSLock()
    private var stubs: [EconomySpeechStub]
    private var captured: [Request] = []
    init(stubs: [EconomySpeechStub]) { self.stubs = stubs }
    var requests: [Request] { lock.withLock { captured } }
    func take(_ request: URLRequest, body: Data) -> EconomySpeechStub? {
        lock.withLock {
            captured.append(.init(method: request.httpMethod, url: request.url,
                                  accept: request.value(forHTTPHeaderField: "Accept"), body: body))
            return stubs.isEmpty ? nil : stubs.removeFirst()
        }
    }
}

private struct EconomySpeechHTTPFixture {
    let id = UUID().uuidString
    let suite: String
    let defaults: UserDefaults
    let session: URLSession
    let script: EconomySpeechScript
    init(stubs: [EconomySpeechStub]) throws {
        suite = "EconomySpeechTransportTests.\(id)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        script = EconomySpeechScript(stubs: stubs)
        EconomySpeechURLProtocol.register(script, id: id)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EconomySpeechURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Doppiko-Speech-Fixture": id]
        config.urlCache = nil
        session = URLSession(configuration: config)
    }
    @MainActor func client(ledger: BudgetLedger) -> OpenAIClient {
        OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                     keyProvider: { "offline-test-key" }, speechTransport: .speechAPI,
                     speechSocketFactory: { _ in ForbiddenEconomySpeechSocket() }, session: session)
    }
    func close() {
        session.invalidateAndCancel()
        EconomySpeechURLProtocol.unregister(id: id)
        defaults.removePersistentDomain(forName: suite)
    }
}

/// Intercepts every endpoint, including unexpected ones; an unregistered fixture
/// fails locally instead of allowing a request to reach the external network.
private final class EconomySpeechURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var scripts: [String: EconomySpeechScript] = [:]
    static func register(_ script: EconomySpeechScript, id: String) { lock.withLock { scripts[id] = script } }
    static func unregister(id: String) { _ = lock.withLock { scripts.removeValue(forKey: id) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-Doppiko-Speech-Fixture"),
              let script = Self.lock.withLock({ Self.scripts[id] }),
              let stub = script.take(request, body: bodyData()),
              let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": stub.contentType]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Exercise byte framing without depending on URLSession batch sizes.
        for chunk in [Data(stub.body.prefix(11)), Data(stub.body.dropFirst(11))] where !chunk.isEmpty {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    private func bodyData() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            body.append(contentsOf: buffer.prefix(count))
        }
        return body
    }
}

private final class ForbiddenEconomySpeechSocket: SpeechSocket, @unchecked Sendable {
    var isRunning: Bool { false }
    func resume() {}
    func close() {}
    func ping() async throws { throw URLError(.unsupportedURL) }
    func send(_ message: URLSessionWebSocketTask.Message) async throws { throw URLError(.unsupportedURL) }
    func receive() async throws -> URLSessionWebSocketTask.Message { throw URLError(.unsupportedURL) }
}
