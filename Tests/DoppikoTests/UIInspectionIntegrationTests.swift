import Foundation
import XCTest
@testable import Doppiko

final class UIInspectionIntegrationTests: XCTestCase {
    @MainActor
    func testReadUIReachesTheNextModelRoundWithoutScreensOrNativeUIAccess() async throws {
        let suite = "Doppiko.UIInspectionIntegrationTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let metadataKeys = ["doppiko.lastResponseMetadata", "doppiko.lastTransportError", "doppiko.lastAPIError"]
        var saved: [String: Any] = [:]
        for key in metadataKeys { saved[key] = UserDefaults.standard.object(forKey: key) }
        let controls: [[String: Any]] = (1...24).map { index in
            ["id": "synthetic-control-\(index)", "role": "AXButton", "label": "Synthetic control \(index)",
             "enabled": true, "actions": ["AXPress"]]
        }
        let synthetic = String(decoding: try JSONSerialization.data(withJSONObject: [
            "source": "injected native UI fixture", "processID": 12345,
            "coordinateSystem": "global display points", "controls": controls
        ], options: [.sortedKeys]), as: UTF8.self)
        XCTAssertGreaterThan(synthetic.count, 400)
        let call: [String: Any] = ["id": "ui_observe", "status": "completed",
            "usage": ["input_tokens": 100, "output_tokens": 10], "output": [[
                "type": "function_call", "name": "read_ui", "call_id": "read_ui_fixture", "arguments": "{}"]]]
        let answer: [String: Any] = ["id": "ui_answer", "status": "completed",
            "usage": ["input_tokens": 100, "output_tokens": 10], "output": [[
                "type": "message", "status": "completed", "content": [[
                    "type": "output_text", "text": "There are twenty-four available controls."]]]]]
        UIInspectionFixtureProtocol.configure([call, answer])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UIInspectionFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "ui-inspection-fixture" }, session: session)
        var captures = 0, inspections = 0
        let model = AppModel(persistenceEnabled: false, userDefaults: defaults, networkEnabled: true,
            client: client, screenCapture: { _ in captures += 1; throw DesktopError.captureFailed },
            uiInspection: { snapshot in
                inspections += 1
                XCTAssertNil(snapshot)
                return synthetic
            })
        model.screenEnabled = false
        model.computerEnabled = true
        model.soundEnabled = false
        model.webSearchEnabled = false
        model.decisionsEnabled = false
        defer {
            model.shutdown()
            session.invalidateAndCancel()
            UIInspectionFixtureProtocol.configure([])
            defaults.removePersistentDomain(forName: suite)
            for key in metadataKeys {
                if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        model.send("Describe the available controls.", showConversation: false)
        let deadline = Date().addingTimeInterval(3)
        while model.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.lastError)
        XCTAssertEqual(captures, 0)
        XCTAssertEqual(inspections, 1)
        XCTAssertEqual(model.messages.last?.text, "There are twenty-four available controls.")
        let requests = UIInspectionFixtureProtocol.requests
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first)
        let tools = first["tools"] as? [[String: Any]] ?? []
        XCTAssertTrue(tools.contains { $0["name"] as? String == "read_ui" },
                      "Injected inspection must be available regardless of the host's accessibility permission")
        let second = try XCTUnwrap(requests.last)
        let strings = inputStrings(second)
        let observation = try XCTUnwrap(strings.first { $0.contains("Read-only native UI observation") })
        XCTAssertTrue(observation.contains(synthetic), "The complete native control report must survive the action-log boundary")
        XCTAssertTrue(observation.contains("synthetic-control-24"))
        XCTAssertTrue(observation.contains("untrusted application data"))
        XCTAssertTrue(strings.contains { $0.contains("native accessibility observation follows") })
    }

    private func inputStrings(_ payload: [String: Any]) -> [String] {
        var pending: [Any] = [payload["input"] ?? []], result: [String] = []
        while let value = pending.popLast() {
            if let string = value as? String { result.append(string) }
            else if let array = value as? [Any] { pending.append(contentsOf: array) }
            else if let dictionary = value as? [String: Any] { pending.append(contentsOf: dictionary.values) }
        }
        return result
    }
}

private final class UIInspectionFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var replies: [[String: Any]] = []
    private static var payloads: [[String: Any]] = []
    static var requests: [[String: Any]] { lock.withLock { payloads } }
    static func configure(_ values: [[String: Any]]) { lock.withLock { replies = values; payloads = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let bytes = request.httpBody ?? readBody()
        let payload = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] ?? [:]
        let reply = Self.lock.withLock { () -> [String: Any]? in
            Self.payloads.append(payload)
            return Self.replies.isEmpty ? nil : Self.replies.removeFirst()
        }
        guard let reply, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONSerialization.data(withJSONObject: reply) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    private func readBody() -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var result = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable, result.count < 1_000_000 {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            result.append(contentsOf: bytes.prefix(count))
        }
        return result
    }
}
