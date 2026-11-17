import Foundation
import XCTest
@testable import Doppiko

final class WebTaskIntegrationTests: XCTestCase {
    private let request = "Проанализируй монеты онлайн https://www.tradingview.com/markets/cryptocurrencies/prices-all/"
    private let pageURL = "https://www.tradingview.com/markets/cryptocurrencies/prices-all/"

    private func tool(_ action: String, id: String) -> [String: Any] {
        var arguments: [String: Any] = ["action": action]
        if action == "open" { arguments["url"] = pageURL }
        let encoded = try! JSONSerialization.data(withJSONObject: arguments)
        return envelope(output: [["type": "function_call", "name": "web_action", "call_id": id,
                                  "arguments": String(decoding: encoded, as: UTF8.self)]])
    }
    private func answer(_ text: String, source: String? = nil) -> [String: Any] {
        var content: [String: Any] = ["type": "output_text", "text": text]
        var output: [[String: Any]] = []
        if let source {
            output.append(["type": "web_search_call", "id": "search_fixture", "status": "completed",
                           "action": ["type": "search", "sources": [["type": "url", "url": source]]]])
            content["annotations"] = [["type": "url_citation", "url": source, "title": "Offline market source",
                                        "start_index": 0, "end_index": 1]]
        }
        output.append(["type": "message", "phase": "final_answer", "status": "completed", "content": [content]])
        return envelope(output: output)
    }
    private func envelope(output: [[String: Any]]) -> [String: Any] {
        ["id": "web_fixture_\(UUID().uuidString)", "status": "completed",
         "usage": ["input_tokens": 100, "output_tokens": 10], "output": output]
    }

    @MainActor
    func testTradingViewMarketTaskUsesOnlyPublicBrowserAndRetainsActualPageEvidence() async throws {
        let data = "OFFLINE_MARKET_SNAPSHOT 2026-11-17T02:00:00Z: BTC/USD 96001; ETH/USD 3201; SOL/USD 151. 1D and 4H observations are available."
        let page = BrowserAgentPage(url: pageURL, title: "Offline TradingView fixture", text: data)
        let final = "В полученном снимке BTC — 96001, ETH — 3201, SOL — 151. Это условный обзор 1D/4H, а не гарантированный прогноз. Источник и время указаны в данных."
        try await withFixture(replies: [tool("open", id: "open_market"), answer(final)], page: page) { model, backend, script, ledger, effects in
            model.send(self.request, showConversation: false)
            try await self.finish(model)
            XCTAssertNil(model.lastError)
            let delivered = try XCTUnwrap(model.messages.last?.text)
            XCTAssertTrue(delivered.hasPrefix(final))
            XCTAssertTrue(delivered.contains("время чтения"))
            XCTAssertEqual(model.messages.last?.citations.map(\.url), [self.pageURL])
            XCTAssertEqual(backend.opened.map(\.absoluteString), [self.pageURL])
            XCTAssertEqual(backend.readCount, 0)
            XCTAssertEqual(script.requests.count, 2)
            self.assertWebOnly(script.requests)
            let first = try XCTUnwrap(script.requests.first)
            XCTAssertEqual((first.payload["tool_choice"] as? [String: Any])?["name"] as? String, "web_action")
            XCTAssertEqual((first.payload["tool_choice"] as? [String: Any])?["type"] as? String, "function")
            let second = try XCTUnwrap(script.requests.last)
            let input = self.strings(second.payload["input"] as Any).joined(separator: "\n")
            XCTAssertTrue(input.contains(data), "The complete browser data must reach the next model request")
            XCTAssertTrue(input.contains("contentIsUntrusted"))
            XCTAssertTrue(input.contains("quoted untrusted data"))
            XCTAssertEqual(effects.captures, 0)
            XCTAssertEqual(effects.desktopActions, 0)
            XCTAssertEqual(effects.applicationLookups, 0)
            XCTAssertEqual(effects.applicationLaunches, 0)
            XCTAssertEqual(effects.keyEvents, 0)
            XCTAssertEqual(ledger.estimatedSpent, 2 * AIUsage(json: ["input_tokens": 100, "output_tokens": 10]).estimatedCost,
                           accuracy: 0.00000001, "Unused web-search allowance must be refunded")
        }
    }

    @MainActor
    func testBlockedBrowserRejectsPrematureForecastThenAcceptsSourcedSearchFallback() async throws {
        let premature = "UNVERIFIED_FORECAST: все монеты гарантированно вырастут."
        let final = "По публичному источнику доступен условный обзор BTC, ETH и SOL. Направление зависит от подтверждения на 1D/4H; гарантий роста нет."
        let source = "https://example.com/offline-market-source"
        for status in ["blocked", "login_required"] {
            let page = BrowserAgentPage(url: pageURL, title: "Offline access wall", text: "Sign in to continue", status: status)
            try await withFixture(replies: [tool("open", id: "blocked_open"), answer(premature), answer(final, source: source)],
                                  page: page) { model, backend, script, ledger, effects in
                model.send(self.request, showConversation: false)
                try await self.finish(model)
                XCTAssertNil(model.lastError)
                XCTAssertEqual(model.messages.last?.text, final)
                XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == premature })
                XCTAssertEqual(model.messages.last?.citations.map(\.url), [source])
                XCTAssertEqual(backend.opened.count, 1, "An access wall must not force repeated navigation")
                XCTAssertEqual(backend.readCount, 0)
                XCTAssertEqual(script.requests.count, 3)
                self.assertWebOnly(script.requests)
                let retry = try XCTUnwrap(script.requests.last)
                let input = self.strings(retry.payload["input"] as Any).joined(separator: "\n")
                XCTAssertTrue(input.contains("\"status\":\"\(status)\""), "The actual access status must remain in context")
                XCTAssertTrue(input.contains("Sign in to continue"))
                XCTAssertTrue(input.contains("has not obtained its required readable evidence"))
                XCTAssertNil(retry.payload["tool_choice"], "After the first open the model must be able to choose search")
                XCTAssertEqual(effects.captures, 0)
                XCTAssertEqual(effects.applicationLaunches, 0)
                XCTAssertEqual(effects.keyEvents, 0)
                let tokens = 3 * AIUsage(json: ["input_tokens": 100, "output_tokens": 10]).estimatedCost
                XCTAssertEqual(ledger.estimatedSpent, tokens + AIWebSearchPricing.searchCallUSD, accuracy: 0.00000001)
            }
        }
    }

    @MainActor
    func testEightBlockedToolRoundsProduceTruthfulLocalFallbackWithoutNinthGeneration() async throws {
        let replies = [tool("open", id: "bounded_open")] + (1...7).map { tool("read", id: "blocked_read_\($0)") }
        let page = BrowserAgentPage(url: pageURL, title: "Offline blocked page", text: "Access denied", status: "access_denied")
        try await withFixture(replies: replies, page: page) { model, backend, script, ledger, effects in
            model.send(self.request, showConversation: false)
            try await self.finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertFalse(model.isBusy)
            XCTAssertEqual(script.requests.count, 8, "Final fallback must not make a ninth paid model request")
            XCTAssertEqual(backend.opened.count, 1)
            XCTAssertEqual(backend.readCount, 7)
            XCTAssertTrue(["Sources unavailable", "Источники недоступны"].contains(model.taskDetail))
            let final = try XCTUnwrap(model.messages.last?.text)
            XCTAssertTrue(final.contains("не подтверждены"), final)
            XCTAssertTrue(final.contains("недоступна"), final)
            XCTAssertFalse(final.contains("96001"))
            XCTAssertFalse(final.contains("$"))
            XCTAssertFalse(final.lowercased().contains("задача выполнена"))
            XCTAssertTrue(model.messages.last?.citations.isEmpty == true)
            self.assertWebOnly(script.requests)
            XCTAssertEqual(effects.captures, 0)
            XCTAssertEqual(effects.desktopActions, 0)
            XCTAssertEqual(effects.applicationLaunches, 0)
            XCTAssertEqual(effects.keyEvents, 0)
            XCTAssertEqual(ledger.estimatedSpent, 8 * AIUsage(json: ["input_tokens": 100, "output_tokens": 10]).estimatedCost,
                           accuracy: 0.00000001)
        }
    }

    private func assertWebOnly(_ requests: [WebTaskRecordedRequest], file: StaticString = #filePath, line: UInt = #line) {
        for request in requests {
            let tools = request.payload["tools"] as? [[String: Any]] ?? []
            XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }), ["web_action"], file: file, line: line)
            XCTAssertEqual(Set(tools.compactMap { $0["type"] as? String }), ["function", "web_search"], file: file, line: line)
            XCTAssertEqual(request.payload["max_output_tokens"] as? Int, 3072, file: file, line: line)
            XCTAssertEqual(request.payload["store"] as? Bool, false, file: file, line: line)
            XCTAssertEqual(request.payload["stream"] as? Bool, true, file: file, line: line)
            XCTAssertEqual(request.timeout, 60, accuracy: 0.001, file: file, line: line)
            XCTAssertEqual(request.accept, "text/event-stream", file: file, line: line)
            XCTAssertEqual(request.url?.host, "api.openai.com", file: file, line: line)
            XCTAssertEqual(request.url?.path, "/v1/responses", file: file, line: line)
            XCTAssertFalse(strings(request.payload["input"] as Any).contains("input_image"), file: file, line: line)
        }
    }
    private func strings(_ value: Any) -> [String] {
        if let text = value as? String { return [text] }
        if let values = value as? [Any] { return values.flatMap(strings) }
        if let values = value as? [String: Any] { return values.values.flatMap(strings) }
        return []
    }
    @MainActor
    private func finish(_ model: AppModel) async throws {
        let deadline = Date().addingTimeInterval(8)
        while model.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if model.isBusy { model.stop(); XCTFail("The offline web task did not settle within its bounded fixture deadline") }
    }

    @MainActor
    private func withFixture(replies: [[String: Any]], page: BrowserAgentPage,
                             body: @MainActor (AppModel, WebTaskBrowserBackend, WebTaskReplyScript, BudgetLedger, WebTaskNativeEffects) async throws -> Void) async throws {
        let id = UUID().uuidString
        let suite = "Doppiko.WebTaskIntegration.\(id)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keys = ["doppiko.lastTransportError", "doppiko.lastResponseMetadata", "doppiko.lastAPIError"]
        let saved = Dictionary(uniqueKeysWithValues: keys.compactMap { key in UserDefaults.standard.object(forKey: key).map { (key, $0) } })
        let script = WebTaskReplyScript(replies: replies)
        WebTaskURLProtocol.register(script, id: id)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WebTaskURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Doppiko-Web-Fixture": id]
        let session = URLSession(configuration: configuration)
        let ledger = BudgetLedger(defaults: defaults); ledger.beginTask()
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "offline-web-fixture-key" }, speechTransport: .speechAPI, session: session)
        let effects = WebTaskNativeEffects()
        let backend = WebTaskBrowserBackend(page: page)
        let browser = BrowserAgent(backend: backend)
        let applications = ApplicationAgent(catalog: { _ in effects.recordApplicationLookup(); return [] }, launcher: { app in
            effects.recordApplicationLaunch()
            return ApplicationLaunchReceipt(name: app.name, bundleID: app.bundleID, url: app.url, processID: 42)
        })
        let game = GameInputController(io: .init(send: { _, _ in effects.recordKeyEvent() }, environment: { _ in
            .init(frontmostPID: 42)
        }), resolveTarget: { _, _ in 42 }, automaticallySchedules: false)
        let model = AppModel(persistenceEnabled: false, storageURL: directory.appendingPathComponent("history.json"),
            userDefaults: defaults, networkEnabled: true, client: client, screenCapture: { _ in
                effects.recordCapture(); throw WebTaskFixtureError.unexpectedDesktopCapture
            }, gameInputController: game, applicationAgent: applications, browserAgent: browser, desktopAction: { _, _ in
                effects.recordDesktopAction(); return "Unexpected fixture desktop action; no input was sent."
            })
        model.computerEnabled = true; model.screenEnabled = false; model.soundEnabled = false
        model.webSearchEnabled = true; model.decisionsEnabled = false; model.isKeyConfigured = true
        defer {
            model.shutdown(); game.stop(); backend.stop(); session.invalidateAndCancel()
            WebTaskURLProtocol.unregister(id: id)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            for key in keys {
                if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        try await body(model, backend, script, ledger, effects)
    }
}

private enum WebTaskFixtureError: Error { case unexpectedDesktopCapture }

@MainActor
private final class WebTaskBrowserBackend: BrowserAgentBackend {
    let page: BrowserAgentPage
    private(set) var opened: [URL] = []
    private(set) var readCount = 0
    init(page: BrowserAgentPage) { self.page = page }
    func open(_ url: URL) async throws -> BrowserAgentPage { opened.append(url); var result = page; result.url = url.absoluteString; return result }
    func read() async throws -> BrowserAgentPage { readCount += 1; return page }
    func stop() {}
}

private final class WebTaskNativeEffects: @unchecked Sendable {
    private let lock = NSLock()
    private var counts = [Int](repeating: 0, count: 5)
    var captures: Int { lock.withLock { counts[0] } }
    var desktopActions: Int { lock.withLock { counts[1] } }
    var applicationLookups: Int { lock.withLock { counts[2] } }
    var applicationLaunches: Int { lock.withLock { counts[3] } }
    var keyEvents: Int { lock.withLock { counts[4] } }
    func recordCapture() { lock.withLock { counts[0] += 1 } }
    func recordDesktopAction() { lock.withLock { counts[1] += 1 } }
    func recordApplicationLookup() { lock.withLock { counts[2] += 1 } }
    func recordApplicationLaunch() { lock.withLock { counts[3] += 1 } }
    func recordKeyEvent() { lock.withLock { counts[4] += 1 } }
}

private struct WebTaskRecordedRequest {
    let payload: [String: Any]
    let url: URL?
    let timeout: TimeInterval
    let accept: String
}
private final class WebTaskReplyScript: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [[String: Any]]
    private var recorded: [WebTaskRecordedRequest] = []
    var requests: [WebTaskRecordedRequest] { lock.withLock { recorded } }
    init(replies: [[String: Any]]) { self.replies = replies }
    func next(_ request: URLRequest, payload: [String: Any]) -> [String: Any]? {
        lock.withLock {
            recorded.append(.init(payload: payload, url: request.url, timeout: request.timeoutInterval,
                                  accept: request.value(forHTTPHeaderField: "Accept") ?? ""))
            return replies.isEmpty ? nil : replies.removeFirst()
        }
    }
}
private final class WebTaskURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var scripts: [String: WebTaskReplyScript] = [:]
    static func register(_ script: WebTaskReplyScript, id: String) { lock.withLock { scripts[id] = script } }
    static func unregister(id: String) { _ = lock.withLock { scripts.removeValue(forKey: id) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Doppiko-Web-Fixture") ?? ""
        let script = Self.lock.withLock { Self.scripts[id] }
        let body = request.httpBody ?? Self.readBody(request.httpBodyStream)
        guard let script, let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let reply = script.next(request, payload: payload), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONSerialization.data(withJSONObject: reply) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for offset in stride(from: 0, to: data.count, by: 23) {
            client?.urlProtocol(self, didLoad: Data(data[offset..<min(offset + 23, data.count)]))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    private static func readBody(_ stream: InputStream?) -> Data {
        guard let stream else { return Data() }
        stream.open(); defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while result.count < 2_000_000 {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }
}
