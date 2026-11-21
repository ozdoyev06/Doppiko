import Foundation

/// Exercises the shipping client's real streamed transport, decoder and ledger.
/// The injected protocol intercepts every request; no keychain, microphone,
/// screen, AppModel, user history or external service is involved.
@MainActor
enum ResponseOfflineSmoke {
    static func run() async -> Int32 {
        var fields: [String: Any] = ["passed": false, "externalNetworkUsed": false,
            "keychainUsed": false, "microphoneUsed": false, "screenUsed": false, "audioSynthesisUsed": false]
        let suite = "Doppiko.ResponseOfflineSmoke.\(UUID().uuidString)"
        let metadataKeys = ["doppiko.lastCommandRejection", "doppiko.lastResponseMetadata", "doppiko.lastTransportError", "doppiko.lastAPIError"]
        var previousMetadata: [String: Any] = [:]
        for key in metadataKeys { previousMetadata[key] = UserDefaults.standard.object(forKey: key) }
        defer {
            ResponseOfflineProtocol.clear()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            for key in metadataKeys {
                if let value = previousMetadata[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        var stage = "setup"
        do {
            guard let defaults = UserDefaults(suiteName: suite) else { throw CheckFailure.setup }
            let ledger = BudgetLedger(defaults: defaults)
            ledger.totalLimit = 1
            ledger.beginTask()
            try ResponseOfflineProtocol.configure()
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ResponseOfflineProtocol.self]
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 2
            configuration.timeoutIntervalForResource = 3
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                keyProvider: { "offline-response-fixture" }, session: session)
            var previews: [String] = []
            var speechUpdates: [AISpeechTextUpdate] = []
            var responseReturned = false
            var speechBeforeFinal = false
            stage = "respond"
            let operation = Task { @MainActor in
                try await client.respond(input: [["role": "user", "content": "Synthetic offline response check."]],
                    tools: [["type": "web_search", "search_context_size": "low"]],
                    onTextDelta: { previews.append($0) },
                    onPublicSpeech: { update in
                        speechUpdates.append(update)
                        if !responseReturned { speechBeforeFinal = true }
                    })
            }
            let watchdog = Task.detached {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                operation.cancel()
            }
            defer { watchdog.cancel(); operation.cancel() }
            let reply = try await operation.value
            responseReturned = true
            stage = "verify"
            let requests = ResponseOfflineProtocol.requests
            guard requests.count == 1, let request = requests.first else { throw CheckFailure.transport }
            let tools = request["tools"] as? [[String: Any]] ?? []
            let streamRequested = request["stream"] as? Bool == true
            let searchLow = tools.contains { $0["type"] as? String == "web_search" && $0["search_context_size"] as? String == "low" }
            let bounded = request["max_tool_calls"] as? Int == 1
            let sourcesIncluded = (request["include"] as? [String] ?? []).contains("web_search_call.action.sources")
            let finalVerified = reply.text == ResponseOfflineProtocol.finalText && reply.calls.isEmpty
            let previewVerified = previews.contains { !$0.isEmpty && $0 != reply.text && reply.text.hasPrefix($0) }
                && previews.last == reply.text
            let citationVerified = reply.citations.count == 1
                && reply.citations.first?.validatedURL?.absoluteString == ResponseOfflineProtocol.sourceURL
            let fee = ledger.estimatedSpent - reply.usage.estimatedCost
            let settled = abs(fee - 0.01) < 0.00000001 && reply.searchCallCount == 1
            let acceptedSSE = ResponseOfflineProtocol.accepts == ["text/event-stream"]
            let speechVerified = speechBeforeFinal && speechUpdates.count >= 2
                && speechUpdates.allSatisfy { $0.phase == .finalAnswer && reply.text.hasPrefix($0.text) }
                && speechUpdates.last?.text == reply.text
            fields.merge(["fixtureRequests": requests.count, "streamRequested": streamRequested,
                "searchContextLow": searchLow, "toolCallsBounded": bounded, "sourcesIncluded": sourcesIncluded,
                "previewVerified": previewVerified, "finalVerified": finalVerified,
                "citationVerified": citationVerified, "searchCalls": reply.searchCallCount,
                "searchFeeUSD": (fee * 100_000_000).rounded() / 100_000_000,
                "ledgerSettled": settled, "acceptedSSE": acceptedSSE]) { _, new in new }
            fields["publicSpeechVerified"] = speechVerified
            fields["publicSpeechCallbacks"] = speechUpdates.count
            fields["passed"] = streamRequested && searchLow && bounded && sourcesIncluded
                && finalVerified && previewVerified && citationVerified && settled && acceptedSSE && speechVerified
        } catch {
            fields["stage"] = stage
            fields["errorCode"] = (error as NSError).code
        }
        if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) { print("RESPONSE_CHECK " + text) }
        return fields["passed"] as? Bool == true ? 0 : 1
    }

    private enum CheckFailure: Error { case setup, transport }
}

private final class ResponseOfflineProtocol: URLProtocol {
    static let finalText = "Hello 🙂 Привет"
    static let sourceURL = "https://example.com/offline-source"
    private static let lock = NSLock()
    private static var response = Data()
    private static var payloads: [[String: Any]] = []
    private static var headers: [String] = []
    private var stopped = false
    static var requests: [[String: Any]] { lock.withLock { payloads } }
    static var accepts: [String] { lock.withLock { headers } }

    static func configure() throws {
        let search: [String: Any] = ["type": "web_search_call", "id": "offline_search", "status": "completed",
            "action": ["type": "search", "sources": [["type": "url", "url": sourceURL, "title": "Offline source"]]]]
        let outputText: [String: Any] = ["type": "output_text", "text": finalText,
            "annotations": [["type": "url_citation", "url": sourceURL, "title": "Offline source", "start_index": 0, "end_index": 5]]]
        let message: [String: Any] = ["type": "message", "phase": "final_answer", "status": "completed", "content": [outputText]]
        let completed: [String: Any] = ["id": "offline_response", "status": "completed",
            "usage": ["input_tokens": 100, "output_tokens": 10], "output": [search, message]]
        let events: [[String: Any]] = [
            ["type": "response.output_item.added", "output_index": 1, "item": ["type": "message", "phase": "final_answer"]],
            ["type": "response.output_text.delta", "output_index": 1, "content_index": 0, "delta": "Hello "],
            ["type": "response.output_text.delta", "output_index": 1, "content_index": 0, "delta": "🙂 "],
            ["type": "response.output_text.delta", "output_index": 1, "content_index": 0, "delta": "Привет"],
            ["type": "response.completed", "response": completed]
        ]
        var wire = Data(": offline fixture\r\n\r\n".utf8)
        for event in events {
            wire.append(Data("event: response\r\ndata: ".utf8))
            wire.append(try JSONSerialization.data(withJSONObject: event))
            wire.append(Data("\r\n\r\n".utf8))
        }
        lock.withLock { response = wire; payloads = []; headers = [] }
    }
    static func clear() { lock.withLock { response = Data(); payloads = []; headers = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.lock.withLock { stopped = true } }
    override func startLoading() {
        guard request.httpMethod == "POST", request.url?.host == "api.openai.com",
              request.url?.path == "/v1/responses" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        let body = request.httpBody ?? readBody()
        guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let url = request.url,
              let reply = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                  headerFields: ["Content-Type": "text/event-stream"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        let wire = Self.lock.withLock { () -> Data in
            Self.payloads.append(payload)
            Self.headers.append(request.value(forHTTPHeaderField: "Accept") ?? "")
            return Self.response
        }
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        // Split UTF-8 and SSE delimiters to exercise real byte framing too.
        for offset in stride(from: 0, to: wire.count, by: 3) {
            guard !Self.lock.withLock({ stopped }) else { return }
            client?.urlProtocol(self, didLoad: Data(wire[offset..<min(wire.count, offset + 3)]))
        }
        guard !Self.lock.withLock({ stopped }) else { return }
        client?.urlProtocolDidFinishLoading(self)
    }
    private func readBody() -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable, data.count < 65_536 {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            data.append(contentsOf: bytes.prefix(count))
        }
        return data
    }
}
