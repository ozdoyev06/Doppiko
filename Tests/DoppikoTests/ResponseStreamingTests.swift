import Foundation
import XCTest
@testable import Doppiko

final class ResponseStreamingTests: XCTestCase {
    private static let input: [[String: Any]] = [["role": "user", "content": "Hi"]]
    private static let webTool: [[String: Any]] = [["type": "web_search", "search_context_size": "low"]]
    private func answer(_ text: String = "Hello", actions: [String] = []) -> [String: Any] {
        let searches: [[String: Any]] = actions.enumerated().map { index, action in
            ["type": "web_search_call", "id": "search_\(index)", "status": "completed", "action": ["type": action]]
        }
        return ["id": "stream_fixture", "status": "completed", "usage": ["input_tokens": 100, "output_tokens": 10],
                "output": searches + [["type": "message", "phase": "final_answer", "status": "completed",
                                         "content": [["type": "output_text", "text": text]]]]]
    }
    private func added(_ index: Int = 0, phase: String = "final_answer") -> [String: Any] {
        ["type": "response.output_item.added", "output_index": index, "item": ["type": "message", "phase": phase]]
    }
    private func delta(_ value: String, index: Int = 0) -> [String: Any] {
        ["type": "response.output_text.delta", "output_index": index, "content_index": 0, "delta": value]
    }
    private func wire(_ events: [[String: Any]]) throws -> Data {
        var data = Data(": keepalive\r\n\r\n".utf8)
        for event in events {
            data.append(Data("event: response\r\ndata: ".utf8))
            data.append(try JSONSerialization.data(withJSONObject: event))
            data.append(Data("\r\n\r\n".utf8))
        }
        return data
    }
    private func accumulate(_ events: [[String: Any]]) throws -> (ResponseStreamAccumulator, [String]) {
        var framer = ResponseByteLineFramer(), stream = ResponseStreamAccumulator()
        var previews: [String] = []
        for byte in try wire(events) {
            if let line = try framer.consume(byte: byte), let preview = try stream.consume(line: line) { previews.append(preview) }
        }
        return (stream, previews)
    }

    func testByteFramingPreservesSplitUnicodeAndFullAccumulatedPreview() throws {
        let final = answer("Hi 🙂 Привет")
        let (stream, previews) = try accumulate([added(), delta("Hi "), delta("🙂 "), delta("Привет"),
                                                ["type": "response.completed", "response": final]])
        XCTAssertEqual(previews, ["Hi ", "Hi 🙂 ", "Hi 🙂 Привет"])
        XCTAssertEqual(try AIResponseDecoder.decode(stream.finish()).text, "Hi 🙂 Привет")
    }

    func testCommentaryUnknownItemsAndFunctionArgumentDeltasNeverBecomeAnswerText() throws {
        let (stream, previews) = try accumulate([
            delta("Unknown output"), added(0, phase: "commentary"), delta("Private plan"),
            ["type": "response.output_item.added", "output_index": 1, "item": ["type": "function_call"]],
            ["type": "response.function_call_arguments.delta", "output_index": 1, "delta": "{\"action\":\"click\"}"],
            added(2), delta("Final", index: 2), ["type": "response.completed", "response": answer("Final")]])
        XCTAssertEqual(previews, ["Final"])
        XCTAssertEqual(try AIResponseDecoder.decode(stream.finish()).text, "Final")
    }

    func testTextDoneWithoutCompletedEnvelopeIsNeverAuthoritative() throws {
        let (stream, _) = try accumulate([added(), delta("Partial"), ["type": "response.output_text.done", "text": "Partial"]])
        XCTAssertThrowsError(try stream.finish())
    }

    func testOptionalPhaseStreamsProvisionalTextAndLateCommentaryIsNeverCommitted() throws {
        var final = answer("Final answer")
        var output = final["output"] as? [[String: Any]] ?? []
        output.insert(["type": "message", "phase": "commentary", "status": "completed",
                       "content": [["type": "output_text", "text": "Public progress update"]]], at: 0)
        final["output"] = output
        let (stream, previews) = try accumulate([
            ["type": "response.output_item.added", "output_index": 0, "item": ["type": "message"]],
            delta("Public progress update"),
            ["type": "response.output_item.done", "output_index": 0, "item": ["type": "message", "phase": "commentary"]],
            added(1), delta("Final answer", index: 1), ["type": "response.completed", "response": final]])
        XCTAssertEqual(previews, ["Public progress update", "", "Final answer"])
        XCTAssertEqual(try AIResponseDecoder.decode(stream.finish()).text, "Final answer")
    }

    func testUnphasedAssistantMessageStreamsBeforeAnyDoneEvent() throws {
        let (stream, previews) = try accumulate([
            ["type": "response.output_item.added", "output_index": 0, "item": ["type": "message"]],
            delta("Hello"), delta(" world")])
        XCTAssertEqual(previews, ["Hello", "Hello world"])
        XCTAssertEqual(stream.text, "Hello world")
        XCTAssertThrowsError(try stream.finish(), "Preview remains uncommitted without a completed envelope")
    }

    func testIncompleteEnvelopeWithEarlierValidToolCallDoesNotReturnAnyExecutableCalls() throws {
        let response: [String: Any] = ["status": "incomplete", "incomplete_details": ["reason": "max_output_tokens"],
            "output": [["type": "function_call", "name": "desktop_action", "call_id": "valid", "arguments": "{\"action\":\"click\"}"],
                       ["type": "function_call", "name": "desktop_action", "call_id": "partial", "arguments": "{\"action\":"]]]
        let (stream, _) = try accumulate([["type": "response.incomplete", "response": response]])
        XCTAssertThrowsError(try AIResponseDecoder.decode(stream.finish())) { error in
            guard case OpenAIError.responseOutputLimit = error else { return XCTFail("Expected incomplete response") }
        }
    }

    func testCitationsAreSafeClickableAndPreserveLiteralUnicodeText() throws {
        var response = answer("🙂 Evidence")
        response["output"] = [["type": "message", "status": "completed", "content": [["type": "output_text", "text": "🙂 Evidence",
            "annotations": [["type": "url_citation", "start_index": 2, "end_index": 10, "url": "https://example.com/source", "title": "Source"],
                            ["type": "url_citation", "start_index": 0, "end_index": 1, "url": "javascript:alert(1)", "title": "Unsafe"]]]]]]
        let reply = try AIResponseDecoder.decode(response)
        XCTAssertEqual(reply.citations.count, 1)
        let rendered = AICitation.attributedText(reply.text, citations: reply.citations)
        XCTAssertEqual(String(rendered.characters), "🙂 Evidence [1]")
        XCTAssertEqual(rendered.runs.compactMap { $0.link }.first?.absoluteString, "https://example.com/source")
        let literal = AICitation.attributedText("[literal](file:///secret) 🙂", citations: [
            .init(url: "https://example.com", title: "Fallback", startIndex: -1, endIndex: Int.max),
            .init(url: "file:///secret", title: "Unsafe", startIndex: 0, endIndex: 0)])
        XCTAssertEqual(String(literal.characters), "[literal](file:///secret) 🙂 [1]")
        XCTAssertEqual(literal.runs.compactMap { $0.link }.count, 1)
        let family = "👨‍👩‍👧‍👦 family"
        let familyLink = AICitation.attributedText(family, citations: [
            .init(url: "https://example.com", title: "Family", startIndex: 0, endIndex: 1)])
        XCTAssertEqual(String(familyLink.characters), "👨‍👩‍👧‍👦 [1] family")
    }

    @MainActor
    func testWebSearchChargesOnlySearchActions() {
        let response = answer(actions: ["search", "open_page", "find_in_page", "search"])
        XCTAssertEqual(AIWebSearchPricing.counts(in: response).search, 2)
        XCTAssertEqual(AIWebSearchPricing.counts(in: response).uncertain, 0)
        XCTAssertEqual(AIWebSearchPricing.searchCallUSD, 0.01)
        XCTAssertGreaterThan(OpenAIClient.reservationEstimate(input: Self.input, tools: Self.webTool, instructions: ""),
                             OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: "") + 0.01)
    }

    @MainActor
    func testStreamingJSONFallbackUsesTheSameCallAndFlushesFinalText() async throws {
        try await withClient([.json(answer())]) { client, _ in
            var previews: [String] = []
            let reply = try await client.respond(input: Self.input, onTextDelta: { previews.append($0) })
            XCTAssertEqual(reply.text, "Hello")
            XCTAssertEqual(previews.last, "Hello")
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            XCTAssertEqual(ResponseStreamProtocol.requests.first?["stream"] as? Bool, true)
            XCTAssertEqual(ResponseStreamProtocol.accepts, ["text/event-stream"])
        }
    }

    @MainActor
    func testCancellationBeforeHTTPHeadersClosesTheStreamAndDoesNotRetry() async throws {
        try await withClient([.holdBeforeHeaders]) { client, ledger in
            let operation = Task { try await client.respond(input: Self.input, onTextDelta: { _ in }) }
            let deadline = Date().addingTimeInterval(1)
            while ResponseStreamProtocol.requests.isEmpty && Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            operation.cancel()
            do { _ = try await operation.value; XCTFail("Cancellation must finish before any HTTP headers") }
            catch { XCTAssertTrue(error is CancellationError || (error as NSError).code == URLError.cancelled.rawValue) }
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            XCTAssertEqual(ledger.estimatedSpent, OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: ""), accuracy: 0.00000001)
        }
    }

    @MainActor
    func testTransportCancellationBeforeStartFinishesWithoutOpeningAnyRequest() async throws {
        ResponseStreamProtocol.configure([])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResponseStreamProtocol.self]
        let transport = ResponseHTTPStream(configuration: configuration)
        transport.cancel()
        transport.start(URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!))
        var sawCompletion = false
        for await _ in transport.events {
            if let completion = transport.take().completion {
                XCTAssertThrowsError(try completion.get())
                sawCompletion = true
            }
        }
        XCTAssertTrue(sawCompletion)
        XCTAssertTrue(ResponseStreamProtocol.requests.isEmpty)
        XCTAssertEqual(transport.receivedBytes, 0)
    }

    @MainActor
    func testStreamingPublishesPreviewAndAlwaysFlushesTheVerifiedFinalText() async throws {
        let body = try wire([added(), delta("Hi "), delta("🙂"), ["type": "response.completed", "response": answer("Hi 🙂")]])
        try await withClient([.stream(body, nil)]) { client, ledger in
            var previews: [String] = []
            let reply = try await client.respond(input: Self.input, onTextDelta: { previews.append($0) })
            XCTAssertEqual(reply.text, "Hi 🙂")
            XCTAssertEqual(previews.first, "Hi ")
            XCTAssertEqual(previews.last, "Hi 🙂")
            XCTAssertEqual(ledger.estimatedSpent, reply.usage.estimatedCost, accuracy: 0.00000001)
        }
    }

    @MainActor
    func testConnectionLossAfterPartialBytesNeverReplaysGeneration() async throws {
        let body = try wire([added(), delta("Partial")])
        try await withClient([.stream(body, .networkConnectionLost), .json(answer("Must not appear"))]) { client, ledger in
            var previews: [String] = []
            do { _ = try await client.respond(input: Self.input, onTextDelta: { previews.append($0) }); XCTFail("Partial stream must fail") }
            catch { }
            XCTAssertEqual(previews.first, "Partial")
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            XCTAssertEqual(ledger.estimatedSpent, OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: ""), accuracy: 0.00000001)
        }
    }

    @MainActor
    func testZeroByteConnectionLossCanRetryOnceWithBothChargesReserved() async throws {
        try await withClient([.failure(.networkConnectionLost), .json(answer())]) { client, ledger in
            let reply = try await client.respond(input: Self.input, onTextDelta: { _ in })
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 2)
            let reserve = OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: "")
            XCTAssertEqual(ledger.estimatedSpent, reserve + reply.usage.estimatedCost, accuracy: 0.00000001)
        }
    }

    @MainActor
    func testBuiltInSearchIsNeverReplayedEvenBeforeResponseBytes() async throws {
        try await withClient([.failure(.networkConnectionLost), .json(answer())]) { client, _ in
            do { _ = try await client.respond(input: Self.input, tools: Self.webTool, onTextDelta: { _ in }); XCTFail("Built-in tools cannot be replayed") }
            catch { }
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
        }
    }

    @MainActor
    func testWebFeeAndUnusedSearchAllowanceReconcileAgainstActualCalls() async throws {
        for actions in [["search"], ["open_page", "find_in_page"], []] {
            try await withClient([.json(answer(actions: actions))]) { client, ledger in
                let reply = try await client.respond(input: Self.input, tools: Self.webTool)
                let count = actions.filter { $0 == "search" }.count
                XCTAssertEqual(reply.searchCallCount, count)
                XCTAssertEqual(ledger.estimatedSpent, reply.usage.estimatedCost + Double(count) * 0.01, accuracy: 0.00000001)
                let request = try XCTUnwrap(ResponseStreamProtocol.requests.first)
                XCTAssertEqual(request["max_tool_calls"] as? Int, 1)
                XCTAssertEqual(request["include"] as? [String], ["web_search_call.action.sources"])
            }
        }
    }

    @MainActor
    func testSearchBudgetRejectsBeforeAnyNetworkRequest() async throws {
        try await withClient([]) { client, ledger in
            ledger.totalLimit = 0.01
            do { _ = try await client.respond(input: Self.input, tools: Self.webTool); XCTFail("Search needs its fee reserved before sending") }
            catch { guard case OpenAIError.budget = error else { return XCTFail("Expected budget rejection") } }
            XCTAssertTrue(ResponseStreamProtocol.requests.isEmpty)
            XCTAssertEqual(ledger.estimatedSpent, 0)
        }
    }

    @MainActor
    private func withClient(_ steps: [ResponseStreamProtocol.Step],
                            body: @MainActor (OpenAIClient, BudgetLedger) async throws -> Void) async throws {
        ResponseTransportTrace.note("fixture.helper.enter")
        let suite = "ResponseStreamingTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let keys = ["doppiko.lastTransportError", "doppiko.lastResponseMetadata", "doppiko.lastAPIError"]
        var saved: [String: Any] = [:]
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        ResponseStreamProtocol.configure(steps)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResponseStreamProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel(); defaults.removePersistentDomain(forName: suite)
            for key in keys {
                if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "test-key" }, session: session)
        ResponseTransportTrace.note("fixture.helper.before.body")
        try await body(client, ledger)
    }
}

private final class ResponseStreamProtocol: URLProtocol {
    enum Step { case json([String: Any]), stream(Data, URLError.Code?), failure(URLError.Code), holdBeforeHeaders }
    private static let lock = NSLock()
    private static var steps: [Step] = []
    private static var payloads: [[String: Any]] = []
    private static var headers: [String] = []
    private var stopped = false
    static var requests: [[String: Any]] { lock.withLock { payloads } }
    static var accepts: [String] { lock.withLock { headers } }
    static func configure(_ values: [Step]) { lock.withLock { steps = values; payloads = []; headers = [] } }
    override class func canInit(with request: URLRequest) -> Bool { ResponseTransportTrace.note("fixture.canInit"); return true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.lock.withLock { stopped = true } }
    override func startLoading() {
        ResponseTransportTrace.note("fixture.startLoading.before.body")
        let body = request.httpBody ?? readBody()
        ResponseTransportTrace.note("fixture.startLoading.after.body")
        let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let step = Self.lock.withLock { () -> Step in
            Self.payloads.append(payload); Self.headers.append(request.value(forHTTPHeaderField: "Accept") ?? "")
            return Self.steps.isEmpty ? .failure(.badServerResponse) : Self.steps.removeFirst()
        }
        switch step {
        case .holdBeforeHeaders: break
        case .failure(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .json(let json): deliver((try? JSONSerialization.data(withJSONObject: json)) ?? Data(), mime: "application/json", failure: nil)
        case .stream(let data, let failure): deliver(data, mime: "text/event-stream", failure: failure)
        }
    }
    private func deliver(_ data: Data, mime: String, failure: URLError.Code?) {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": mime]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Deliberately split multibyte characters and SSE frame boundaries.
        for offset in stride(from: 0, to: data.count, by: 3) {
            client?.urlProtocol(self, didLoad: Data(data[offset..<min(data.count, offset + 3)]))
        }
        if let failure {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { [self] in
                guard !Self.lock.withLock({ stopped }) else { return }
                client?.urlProtocol(self, didFailWithError: URLError(failure))
            }
        } else { client?.urlProtocolDidFinishLoading(self) }
    }
    private func readBody() -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}
