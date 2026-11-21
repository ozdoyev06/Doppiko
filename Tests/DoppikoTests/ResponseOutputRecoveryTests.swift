import Foundation
import XCTest
@testable import Doppiko

final class ResponseOutputRecoveryTests: XCTestCase {
    private static let input: [[String: Any]] = [["role": "user", "content": "Draw a detailed landscape."]]
    private static let tools: [[String: Any]] = [["type": "function", "name": "canvas_action"]]

    private static func call(_ id: String, arguments: String) -> [String: Any] {
        ["type": "function_call", "status": "completed", "name": "canvas_action", "call_id": id, "arguments": arguments]
    }

    private static var incomplete: [String: Any] {
        ["id": "discarded_response", "status": "incomplete", "incomplete_details": ["reason": "max_output_tokens"],
         "usage": ["input_tokens": 100, "output_tokens": 4096],
         "output": [call("discarded_valid_call", arguments: "{\"action\":\"clear\"}"),
                    call("discarded_partial_call", arguments: "{\"action\":\"add\",\"shapes\":[")]]
    }

    private static var completed: [String: Any] {
        ["id": "completed_response", "status": "completed", "usage": ["input_tokens": 200, "output_tokens": 40],
         "output": [call("only_executable_call", arguments: "{\"action\":\"inspect\"}")]]
    }

    @MainActor
    private func withClient(_ steps: [OutputRecoveryFixture.Step],
                            body: @MainActor (OpenAIClient, BudgetLedger) async throws -> Void) async throws {
        let suite = "ResponseOutputRecoveryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let keys = ["doppiko.lastCommandRejection", "doppiko.lastResponseMetadata", "doppiko.lastTransportError", "doppiko.lastAPIError"]
        let saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
        OutputRecoveryFixture.configure(steps)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OutputRecoveryFixture.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: suite)
            for key in keys {
                if let value = saved[key] ?? nil { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "fixture-key" }, session: session)
        try await body(client, ledger)
    }

    @MainActor
    func testTruncatedJSONRetriesAtomicallyWithLargerAllowanceAndBillsBothAttempts() async throws {
        try await withClient([.json(Self.incomplete), .json(Self.completed)]) { client, ledger in
            var statuses: [String] = []
            client.onStatus = { statuses.append($0) }
            let reply = try await client.respond(input: Self.input, tools: Self.tools, maxOutputTokens: 16_384, requiredTool: "canvas_action")
            XCTAssertEqual(reply.calls.map(\.callID), ["only_executable_call"])
            XCTAssertEqual(reply.usage.inputTokens, 300)
            XCTAssertEqual(reply.usage.outputTokens, 4136)
            XCTAssertEqual(ledger.estimatedSpent, reply.usage.estimatedCost, accuracy: 0.0000001)
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 2)
            for request in OutputRecoveryFixture.requests {
                XCTAssertEqual(request["tool_choice"] as? [String: String], ["type": "function", "name": "canvas_action"])
                XCTAssertEqual(request["parallel_tool_calls"] as? Bool, false)
            }
            XCTAssertEqual(OutputRecoveryFixture.requests[0]["max_output_tokens"] as? Int, 16_384)
            XCTAssertEqual(OutputRecoveryFixture.requests[1]["max_output_tokens"] as? Int, 32_768)
            XCTAssertTrue((OutputRecoveryFixture.requests[1]["instructions"] as? String ?? "").contains("None of its function calls were executed"))
            XCTAssertEqual(statuses.count, 1)
            let metadata = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "doppiko.lastResponseMetadata"))
            XCTAssertEqual(metadata["outputRecoveryAttempts"] as? Int, 1)
            XCTAssertEqual(metadata["totalOutputTokens"] as? Int, 4136)
        }
    }

    @MainActor
    func testSSEValidEarlierCallCannotEscapeAnIncompleteTerminalEnvelope() async throws {
        try await withClient([.sse(Self.incomplete), .sse(Self.completed)]) { client, ledger in
            let reply = try await client.respond(input: Self.input, tools: Self.tools, maxOutputTokens: 4096, requiredTool: "canvas_action",
                                                  onTextDelta: { _ in })
            XCTAssertEqual(reply.calls.map(\.callID), ["only_executable_call"])
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 2)
            for request in OutputRecoveryFixture.requests {
                XCTAssertEqual(request["tool_choice"] as? [String: String], ["type": "function", "name": "canvas_action"])
            }
            XCTAssertEqual(OutputRecoveryFixture.requests[1]["max_output_tokens"] as? Int, 8192)
            XCTAssertEqual(ledger.estimatedSpent, reply.usage.estimatedCost, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testUnavailableRequiredToolIsRejectedBeforeSendingOrReserving() async throws {
        try await withClient([.json(Self.completed)]) { client, ledger in
            do {
                _ = try await client.respond(input: Self.input, tools: Self.tools, requiredTool: "unavailable")
                XCTFail("A required function must be in the advertised tools")
            } catch OpenAIError.inputLimit { }
            XCTAssertTrue(OutputRecoveryFixture.requests.isEmpty)
            XCTAssertEqual(ledger.estimatedSpent, 0)
        }
    }

    @MainActor
    func testSecondIncompleteResponseStopsAndRetainsBothActualCharges() async throws {
        try await withClient([.json(Self.incomplete), .json(Self.incomplete), .json(Self.completed)]) { client, ledger in
            do {
                _ = try await client.respond(input: Self.input, tools: Self.tools)
                XCTFail("No partial command may escape after bounded recovery.")
            } catch OpenAIError.responseOutputLimit { }
            catch { XCTFail("Expected output limit, received \(error)") }
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 2)
            let usage = AIUsage(json: Self.incomplete["usage"] as? [String: Any] ?? [:])
            XCTAssertEqual(ledger.estimatedSpent, usage.estimatedCost * 2, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testRecoveryCannotBypassTaskBudget() async throws {
        try await withClient([.json(Self.incomplete), .json(Self.completed)]) { client, ledger in
            ledger.taskLimitEnabled = true
            ledger.taskLimit = OpenAIClient.reservationEstimate(input: Self.input, tools: Self.tools,
                                                                 instructions: "", maxOutputTokens: 4096) + 0.001
            do {
                _ = try await client.respond(input: Self.input, tools: Self.tools, maxOutputTokens: 4096)
                XCTFail("Recovery must independently fit the unchanged budget.")
            } catch OpenAIError.budget { }
            catch { XCTFail("Expected budget rejection, received \(error)") }
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 1)
            let usage = AIUsage(json: Self.incomplete["usage"] as? [String: Any] ?? [:])
            XCTAssertEqual(ledger.estimatedSpent, usage.estimatedCost, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testCancellationAfterFirstResponsePreventsRecoveryReservationAndSend() async throws {
        try await withClient([.json(Self.incomplete), .json(Self.completed)]) { client, ledger in
            var operation: Task<AIReply, Error>?
            client.onStatus = { _ in operation?.cancel() }
            let task = Task { try await client.respond(input: Self.input, tools: Self.tools, maxOutputTokens: 4096) }
            operation = task
            do { _ = try await task.value; XCTFail("Cancellation must prevent recovery.") }
            catch is CancellationError { }
            catch { XCTFail("Expected cancellation, received \(error)") }
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 1)
            let usage = AIUsage(json: Self.incomplete["usage"] as? [String: Any] ?? [:])
            XCTAssertEqual(ledger.estimatedSpent, usage.estimatedCost, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testProviderToolsAndUnexpectedProviderOutputNeverReplay() async throws {
        try await withClient([.json(Self.incomplete), .json(Self.completed)]) { client, _ in
            do { _ = try await client.respond(input: Self.input, tools: [["type": "web_search"]]); XCTFail("Provider tools must not replay.") }
            catch OpenAIError.responseOutputLimit { }
            catch { XCTFail("Expected output limit.") }
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 1)
        }
        var response = Self.incomplete
        response["output"] = [["type": "web_search_call", "status": "completed"]]
        try await withClient([.json(response), .json(Self.completed)]) { client, _ in
            do { _ = try await client.respond(input: Self.input, tools: Self.tools); XCTFail("Observed provider operations must not replay.") }
            catch OpenAIError.responseOutputLimit { }
            catch { XCTFail("Expected output limit.") }
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 1)
        }
    }

    private func brokenCommand(extra: [[String: Any]] = []) -> [String: Any] {
        ["id": "discarded", "status": "completed", "usage": ["input_tokens": 90, "output_tokens": 14],
         "output": [Self.call("valid_sibling", arguments: "{\"action\":\"clear\"}"),
                    Self.call("bad", arguments: "{private_invalid_payload")] + extra]
    }

    @MainActor
    func testCompletedMalformedCommandsRegenerateOnceWithLocalToolsAndCorrectBilling() async throws {
        let bad = brokenCommand()
        let original = Self.tools + [["type": "computer"], ["type": "web_search"]]
        for stream in [false, true] {
            let steps: [OutputRecoveryFixture.Step] = stream ? [.sse(bad), .sse(Self.completed)] : [.json(bad), .json(Self.completed)]
            try await withClient(steps) { client, ledger in
                var resets = 0
                let preview: (@MainActor (String) -> Void)?
                if stream { preview = { (_: String) in } } else { preview = nil }
                let reply = try await client.respond(input: Self.input, tools: original, instructions: "Original objective.",
                    maxOutputTokens: 2048, requiredTool: "canvas_action", onDiscardedCommand: { resets += 1 }, onTextDelta: preview)
                XCTAssertEqual(reply.calls.map(\.callID), ["only_executable_call"])
                XCTAssertEqual(resets, 1)
                let requests = OutputRecoveryFixture.requests
                XCTAssertEqual(requests.count, 2)
                guard requests.count == 2 else { return }
                let repair = requests[1]
                XCTAssertEqual(requests[0]["input"] as? NSArray, repair["input"] as? NSArray)
                XCTAssertEqual(repair["max_output_tokens"] as? Int, 2048)
                XCTAssertEqual((repair["tool_choice"] as? [String: String])?["name"], "canvas_action")
                XCTAssertEqual((repair["tools"] as? [[String: Any]])?.compactMap { $0["type"] as? String }, ["function", "computer"])
                let hints = try XCTUnwrap(repair["instructions"] as? String)
                XCTAssertTrue(hints.contains("Original objective."))
                XCTAssertTrue(hints.contains("one complete JSON object"))
                XCTAssertFalse(hints.contains("private_invalid_payload"))
                let a = AIUsage(json: bad["usage"] as? [String: Any] ?? [:])
                let b = AIUsage(json: Self.completed["usage"] as? [String: Any] ?? [:])
                XCTAssertEqual(ledger.estimatedSpent, a.estimatedCost + b.estimatedCost, accuracy: 0.0000001)
                let diagnostic = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "doppiko.lastCommandRejection"))
                XCTAssertEqual(diagnostic["state"] as? String, "recovered")
                XCTAssertEqual(Set(diagnostic.keys), ["issue", "state", "time"])
            }
        }
    }

    @MainActor
    func testOutOfBoundsComputerActionIsReplannedBeforeAnyNativeInput() async throws {
        func envelope(_ id: String, x: Int) -> [String: Any] {
            ["status": "completed", "output": [["type": "computer_call", "call_id": id, "status": "completed",
              "actions": [["type": "click", "x": x, "y": 5]]]]]
        }
        try await withClient([.json(envelope("outside", x: 100)), .json(envelope("inside", x: 49))]) { client, _ in
            let reply = try await client.respond(input: Self.input, tools: [["type": "computer"]], computerFrame: (50, 30))
            XCTAssertEqual(reply.calls.map(\.callID), ["inside"])
            XCTAssertEqual(reply.calls.first?.computer?.nativeArguments?["x"] as? Int, 49)
            XCTAssertTrue((OutputRecoveryFixture.requests[1]["instructions"] as? String)?.contains("latest full screenshot") == true)
        }
    }

    @MainActor
    func testTwoMalformedRepliesStopAndCancellationDoesNotSendACorrection() async throws {
        let bad = brokenCommand()
        try await withClient([.json(bad), .json(bad), .json(Self.completed)]) { client, _ in
            do { _ = try await client.respond(input: Self.input, tools: Self.tools); XCTFail("Expected a bounded failure") }
            catch OpenAIError.commandRepairExhausted(let issue) { XCTAssertEqual(issue, .functionArguments) }
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 2)
        }
        try await withClient([.json(bad), .json(Self.completed)]) { client, _ in
            var running: Task<AIReply, Error>?
            client.onStatus = { _ in running?.cancel() }
            let task = Task { try await client.respond(input: Self.input, tools: Self.tools) }
            running = task
            do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 1)
        }
    }

    @MainActor
    func testNoReplayOfProviderOperationsOrPendingApprovals() async throws {
        let checks: [[String: Any]] = [
            ["type": "web_search_call", "status": "completed"],
            ["type": "computer_call", "status": "completed", "pending_safety_checks": [["id": "review"]]],
            ["type": "function_call", "name": "request_confirmation"],
            ["type": "message", "content": [["type": "refusal", "refusal": "declined"]]]]
        for item in checks {
            try await withClient([.json(brokenCommand(extra: [item])), .json(Self.completed)]) { client, _ in
                do { _ = try await client.respond(input: Self.input, tools: Self.tools); XCTFail("Must stop") }
                catch OpenAIError.invalidToolArguments { }
                XCTAssertEqual(OutputRecoveryFixture.requests.count, 1)
            }
        }
    }

    @MainActor
    func testCorrectionCannotReuseAnAlreadyAcknowledgedCallID() async throws {
        let history: [[String: Any]] = Self.input + [["type": "function_call_output", "call_id": "completed_call", "output": "done"]]
        var repeated = Self.completed
        repeated["output"] = [Self.call("completed_call", arguments: "{\"action\":\"clear\"}")]
        try await withClient([.json(brokenCommand()), .json(repeated)]) { client, _ in
            do { _ = try await client.respond(input: history, tools: Self.tools); XCTFail("A completed step must never be returned again") }
            catch OpenAIError.commandRepairExhausted(let issue) { XCTAssertEqual(issue, .identity) }
            XCTAssertEqual(OutputRecoveryFixture.requests.count, 2)
        }
    }

    func testOnlyOutputTruncationRecoversAndTheAllowanceStaysBounded() {
        XCTAssertEqual(AIOutputRecoveryPolicy.outputLimit(reasoningEffort: "none", requested: Int.max), 32_768)
        XCTAssertEqual(AIOutputRecoveryPolicy.outputLimit(reasoningEffort: "low", requested: -1), 256)
        XCTAssertEqual(AIOutputRecoveryPolicy.recoveryLimit(response: Self.incomplete, tools: Self.tools,
                                                            currentLimit: Int.max, recoveryAttempts: 0), 32_768)
        for reason in ["content_filter", "steered", "unknown"] {
            var response = Self.incomplete
            response["incomplete_details"] = ["reason": reason]
            XCTAssertNil(AIOutputRecoveryPolicy.recoveryLimit(response: response, tools: Self.tools,
                                                               currentLimit: 4096, recoveryAttempts: 0))
        }
        for status in ["completed", "failed", "cancelled", "in_progress"] {
            var response = Self.incomplete
            response["status"] = status
            XCTAssertNil(AIOutputRecoveryPolicy.recoveryLimit(response: response, tools: Self.tools,
                                                               currentLimit: 4096, recoveryAttempts: 0))
        }
    }
}

private final class OutputRecoveryFixture: URLProtocol {
    enum Step { case json([String: Any]), sse([String: Any]) }
    private static let lock = NSLock()
    private static var steps: [Step] = []
    private static var captured: [[String: Any]] = []
    static var requests: [[String: Any]] { lock.withLock { captured } }
    static func configure(_ value: [Step]) { lock.withLock { steps = value; captured = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let requestJSON = (try? JSONSerialization.jsonObject(with: Self.body(request))) as? [String: Any] ?? [:]
        let step: Step? = Self.lock.withLock {
            Self.captured.append(requestJSON)
            return Self.steps.isEmpty ? nil : Self.steps.removeFirst()
        }
        guard let step, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        let response: [String: Any]
        let streaming: Bool
        switch step { case .json(let value): response = value; streaming = false
                      case .sse(let value): response = value; streaming = true }
        let data: Data
        if streaming {
            let valid = (response["output"] as? [[String: Any]])?.first ?? [:]
            let status = response["status"] as? String ?? "completed"
            let events: [[String: Any]] = [
                ["type": "response.output_item.done", "output_index": 0, "item": valid],
                ["type": "response." + status, "response": response]
            ]
            data = events.reduce(into: Data()) { wire, event in
                wire.append(Data("data: ".utf8))
                wire.append((try? JSONSerialization.data(withJSONObject: event)) ?? Data())
                wire.append(Data("\n\n".utf8))
            }
        } else { data = (try? JSONSerialization.data(withJSONObject: response)) ?? Data() }
        let headers = ["Content-Type": streaming ? "text/event-stream" : "application/json"]
        guard let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    private static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data(), bytes = [UInt8](repeating: 0, count: 8192)
        while data.count < 2_000_000 {
            let count = stream.read(&bytes, maxLength: bytes.count)
            if count <= 0 { break }
            data.append(contentsOf: bytes.prefix(count))
        }
        return data
    }
    override func stopLoading() { }
}
