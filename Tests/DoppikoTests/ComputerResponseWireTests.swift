import Foundation
import XCTest
@testable import Doppiko

final class ComputerResponseWireTests: XCTestCase {
    private func computer(_ id: String = "call_computer", actions: [[String: Any]] = [["type": "screenshot"]]) -> [String: Any] {
        ["type": "computer_call", "id": "cu_fixture", "call_id": id, "status": "completed",
         "actions": actions, "pending_safety_checks": []]
    }

    private func envelope(_ output: [[String: Any]], status: String = "completed") -> [String: Any] {
        ["id": "resp_fixture", "status": status, "output": output,
         "usage": ["input_tokens": 10, "output_tokens": 2]]
    }

    func testComputerOnlyReplyPreservesOpaqueItemsForStatelessContinuation() throws {
        let reasoning: [String: Any] = ["type": "reasoning", "id": "rs_fixture", "summary": [],
                                         "encrypted_content": "opaque_fixture_ciphertext"]
        let item = computer()
        let reply = try AIResponseDecoder.decode(envelope([reasoning, item]))
        XCTAssertTrue(reply.text.isEmpty)
        XCTAssertEqual(reply.calls.count, 1)
        XCTAssertEqual(reply.calls.first?.name, "computer")
        XCTAssertEqual(reply.calls.first?.callID, "call_computer")
        XCTAssertEqual(reply.calls.first?.arguments["type"] as? String, "computer_call")
        XCTAssertEqual(reply.continuationItems.count, 2)
        XCTAssertEqual(reply.continuationItems.first?["encrypted_content"] as? String, "opaque_fixture_ciphertext")
        XCTAssertEqual(reply.continuationItems.last?["call_id"] as? String, "call_computer")
    }

    func testMalformedOrIncompleteComputerItemRejectsTheEntireResponse() {
        let first: [String: Any] = ["type": "function_call", "name": "read_screen", "call_id": "call_read",
                                     "arguments": "{}", "status": "completed"]
        var pending = computer(); pending["status"] = "in_progress"
        var missingStatus = computer(); missingStatus.removeValue(forKey: "status")
        var emptyID = computer(); emptyID["call_id"] = ""
        for item in [computer(actions: []), computer(actions: [["type": "execute_arbitrary_shell"]]),
                     computer(actions: [["type": "click", "x": true, "y": 10, "button": "left"]]),
                     computer(actions: [["type": "move", "x": "10", "y": 20]]), pending, missingStatus, emptyID] {
            XCTAssertThrowsError(try AIResponseDecoder.decode(envelope([first, item])),
                                 "No earlier valid call may escape a malformed later call")
        }
        XCTAssertThrowsError(try AIResponseDecoder.decode(envelope([computer()], status: "incomplete")))
    }

    func testDuplicateCallIDsAreRejectedAcrossComputerAndFunctionCalls() {
        let duplicate: [String: Any] = ["type": "function_call", "name": "read_screen", "call_id": "call_computer",
                                         "arguments": "{}", "status": "completed"]
        XCTAssertThrowsError(try AIResponseDecoder.decode(envelope([computer(), duplicate])))
        XCTAssertThrowsError(try AIResponseDecoder.decode(envelope([duplicate, computer()])))
        XCTAssertThrowsError(try AIResponseDecoder.decode(envelope([computer(), computer()])))
    }

    func testComputerScreenshotCountsAsAnImageWithoutChargingBase64AsText() {
        let dataURL = "data:image/png;base64," + Data(repeating: 0, count: 100_000).base64EncodedString()
        let estimate = OpenAIClient.inputEstimate([["type": "computer_call_output", "call_id": "call_fixture",
            "output": ["type": "computer_screenshot", "image_url": dataURL, "detail": "original"]]])
        XCTAssertEqual(estimate.images, 1)
        XCTAssertGreaterThanOrEqual(estimate.tokens, OpenAIClient.imageTokenEstimate(dataURL: dataURL))
        XCTAssertLessThan(estimate.tokens, 17_000)
    }

    @MainActor
    func testActualTerraRequestCarriesComputerToolAndEncryptedStatelessContinuation() async throws {
        let reasoning: [String: Any] = ["type": "reasoning", "id": "rs_wire", "summary": [],
                                         "encrypted_content": "opaque_wire_fixture"]
        let final: [String: Any] = ["type": "message", "status": "completed", "content": [["type": "output_text", "text": "Ready."]]]
        try await withClient(replies: [envelope([reasoning, computer()]), envelope([final])]) { client, ledger in
            let tools: [[String: Any]] = [["type": "computer"], ["type": "web_search", "search_context_size": "low"]]
            let first = try await client.respond(input: [["role": "user", "content": "Inspect the current fixture."]],
                tools: tools, maxOutputTokens: 256, requiredTool: "computer", onTextDelta: { _ in })
            let screenshot: [String: Any] = ["type": "computer_call_output", "call_id": "call_computer",
                "output": ["type": "computer_screenshot", "image_url": "data:image/png;base64,fixture", "detail": "original"]]
            let second = try await client.respond(input: first.continuationItems + [screenshot], tools: tools, maxOutputTokens: 256)
            XCTAssertEqual(second.text, "Ready.")
            let requests = ComputerWireProtocol.requests
            XCTAssertEqual(requests.count, 2)
            for payload in requests {
                XCTAssertEqual(payload["model"] as? String, "gpt-6.1-terra")
                XCTAssertEqual(payload["store"] as? Bool, false)
                XCTAssertEqual(payload["parallel_tool_calls"] as? Bool, false)
                XCTAssertEqual(payload["max_tool_calls"] as? Int, 1)
                XCTAssertEqual((payload["reasoning"] as? [String: String])?["effort"], "none")
                XCTAssertEqual(Set(payload["include"] as? [String] ?? []), ["reasoning.encrypted_content", "web_search_call.action.sources"])
                XCTAssertNil(payload["previous_response_id"])
                let offered = payload["tools"] as? [[String: Any]] ?? []
                XCTAssertEqual(offered.first?["type"] as? String, "computer")
                XCTAssertNil(offered.first?["display_width"], "The current computer tool schema has no legacy preview dimensions")
            }
            XCTAssertEqual((requests.first?["tool_choice"] as? [String: String])?["type"], "computer")
            let input = try XCTUnwrap(requests.last?["input"] as? [[String: Any]])
            XCTAssertEqual(input.map { $0["type"] as? String ?? "" }, ["reasoning", "computer_call", "computer_call_output"])
            XCTAssertEqual(input.first?["encrypted_content"] as? String, "opaque_wire_fixture")
            XCTAssertEqual((input.last?["output"] as? [String: Any])?["type"] as? String, "computer_screenshot")
            XCTAssertEqual(ledger.estimatedSpent, 2 * AIUsage(json: ["input_tokens": 10, "output_tokens": 2]).estimatedCost, accuracy: 0.00000001)
        }
    }

    @MainActor
    private func withClient(replies: [[String: Any]], body: @MainActor (OpenAIClient, BudgetLedger) async throws -> Void) async throws {
        let suite = "ComputerResponseWireTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let metadataKeys = ["doppiko.lastResponseMetadata", "doppiko.lastTransportError", "doppiko.lastAPIError"]
        let saved = metadataKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        } }
        ComputerWireProtocol.configure(replies)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ComputerWireProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let ledger = BudgetLedger(defaults: defaults); ledger.beginTask()
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "test-key" }, session: session)
        try await body(client, ledger)
    }
}

private final class ComputerWireProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var replies: [[String: Any]] = []
    private static var recorded: [[String: Any]] = []
    static var requests: [[String: Any]] { lock.withLock { recorded } }
    static func configure(_ values: [[String: Any]]) { lock.withLock { replies = values; recorded = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body: Data
        if let data = request.httpBody { body = data }
        else if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; bytes.append(buffer, count: count) }
            body = bytes
        } else { body = Data() }
        guard let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        let reply = Self.lock.withLock { () -> [String: Any]? in
            Self.recorded.append(payload)
            return Self.replies.isEmpty ? nil : Self.replies.removeFirst()
        }
        guard let reply, let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return }
        let stream = payload["stream"] as? Bool == true
        let object = stream ? ["type": "response.completed", "response": reply] as [String: Any] : reply
        guard let json = try? JSONSerialization.data(withJSONObject: object),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": stream ? "text/event-stream" : "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stream ? Data("data: ".utf8) + json + Data("\n\n".utf8) : json)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
