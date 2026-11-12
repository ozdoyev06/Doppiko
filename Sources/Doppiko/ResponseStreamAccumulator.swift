import Foundation

struct AICitation: Codable, Hashable {
    let url: String
    let title: String
    let startIndex: Int
    let endIndex: Int

    var validatedURL: URL? {
        guard url.utf8.count <= 8192, let value = URL(string: url),
              ["http", "https"].contains(value.scheme?.lowercased() ?? ""),
              value.host?.isEmpty == false, value.user == nil, value.password == nil,
              !url.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return value
    }

    /// Preserve literal answer text. Invalid annotation offsets fall back to
    /// a linked marker at the end instead of unsafe UTF-16 slicing.
    static func attributedText(_ text: String, citations: [AICitation]) -> AttributedString {
        let scalars = Array(text.unicodeScalars)
        var boundaries = [0], scalarOffset = 0
        for character in text { scalarOffset += String(character).unicodeScalars.count; boundaries.append(scalarOffset) }
        var markers: [(offset: Int, number: Int, url: URL)] = []
        var seen = Set<String>()
        for citation in citations.prefix(64) {
            guard let url = citation.validatedURL else { continue }
            let requestedOffset = citation.endIndex >= citation.startIndex && citation.startIndex >= 0 && citation.endIndex <= scalars.count
                ? citation.endIndex : scalars.count
            let offset = boundaries.first(where: { $0 >= requestedOffset }) ?? scalars.count
            guard seen.insert("\(offset)|\(url.absoluteString)").inserted else { continue }
            markers.append((offset, markers.count + 1, url))
        }
        markers.sort { $0.offset == $1.offset ? $0.number < $1.number : $0.offset < $1.offset }
        var result = AttributedString()
        var cursor = 0
        for marker in markers {
            result += AttributedString(String(String.UnicodeScalarView(scalars[cursor..<marker.offset])))
            var link = AttributedString(" [\(marker.number)]")
            link.link = marker.url
            result += link
            cursor = marker.offset
        }
        result += AttributedString(String(String.UnicodeScalarView(scalars[cursor...])))
        return result
    }
}

enum AIWebSearchPricing {
    // Official web_search: $10 / 1,000 search actions. Content tokens are
    // separately billed at model rates and reconciled from reported usage.
    static let searchCallUSD = 0.01
    static let contentReservationTokens = 8_000 // Local headroom estimate, not a fixed provider tariff.
    static func isEnabled(in tools: [[String: Any]]) -> Bool {
        tools.contains { $0["type"] as? String == "web_search" }
    }
    static func counts(in response: [String: Any]) -> (search: Int, uncertain: Int) {
        var search = 0, uncertain = 0
        for item in response["output"] as? [[String: Any]] ?? [] where item["type"] as? String == "web_search_call" {
            switch (item["action"] as? [String: Any])?["type"] as? String {
            case "search": search += 1
            case "open_page", "find_in_page": break
            default: uncertain += 1
            }
        }
        return (search, uncertain)
    }
}

struct ResponseByteLineFramer {
    private var pending = Data()
    private var previousWasCR = false
    mutating func consume(byte: UInt8) throws -> String? {
        if byte == 10 && previousWasCR { previousWasCR = false; return nil }
        previousWasCR = byte == 13
        if byte == 10 || byte == 13 { return try finishLine() }
        guard pending.count < 2_000_000 else { throw OpenAIError.inputLimit }
        pending.append(byte); return nil
    }
    mutating func flush() throws -> String? {
        guard !pending.isEmpty else { return nil }
        return try finishLine()
    }
    private mutating func finishLine() throws -> String {
        guard let line = String(data: pending, encoding: .utf8) else { throw OpenAIError.invalidResponse }
        pending.removeAll(keepingCapacity: true); return line
    }
}

/// Deltas are disposable preview only. Tool arguments never leave this
/// accumulator; the final response is still decoded atomically.
struct ResponseStreamAccumulator {
    private var dataLines: [String] = []
    private var eventBytes = 0
    private var items: [Int: (type: String, phase: String)] = [:]
    private var parts: [Int: [Int: String]] = [:]
    private(set) var text = ""
    private(set) var terminalResponse: [String: Any]?
    private(set) var eventCount = 0

    mutating func consume(line incoming: String) throws -> String? {
        let line = incoming.hasSuffix("\r") ? String(incoming.dropLast()) : incoming
        if line.hasPrefix("data:") {
            let value = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            eventBytes += value.utf8.count
            guard eventBytes <= 2_000_000 else { throw OpenAIError.inputLimit }
            dataLines.append(value)
        } else if line.isEmpty { return try flush() }
        return nil
    }
    mutating func flush() throws -> String? {
        guard !dataLines.isEmpty else { return nil }
        let payload = dataLines.joined(separator: "\n")
        dataLines.removeAll(keepingCapacity: true); eventBytes = 0
        guard payload != "[DONE]" else { return nil }
        guard let bytes = payload.data(using: .utf8),
              let event = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw OpenAIError.invalidResponse }
        eventCount += 1
        guard eventCount <= 100_000, terminalResponse == nil else { throw OpenAIError.invalidResponse }
        let previous = text
        switch event["type"] as? String {
        case "response.output_item.added", "response.output_item.done":
            guard let index = event["output_index"] as? Int, index >= 0, index < 256,
                  let item = event["item"] as? [String: Any] else { throw OpenAIError.invalidResponse }
            items[index] = (item["type"] as? String ?? "", item["phase"] as? String ?? "")
            if item["phase"] as? String == "commentary" { parts.removeValue(forKey: index) }
        case "response.output_text.delta", "response.refusal.delta":
            guard let index = event["output_index"] as? Int, let content = event["content_index"] as? Int,
                  index >= 0, index < 256, content >= 0, content < 64,
                  let delta = event["delta"] as? String else { throw OpenAIError.invalidResponse }
            guard let item = items[index], item.type == "message", item.phase != "commentary" else { return nil }
            let current = parts[index]?[content] ?? ""
            guard current.utf8.count + delta.utf8.count <= 64_000 else { throw OpenAIError.inputLimit }
            parts[index, default: [:]][content] = current + delta
        case "response.completed", "response.incomplete", "response.failed":
            guard let response = event["response"] as? [String: Any] else { throw OpenAIError.invalidResponse }
            terminalResponse = response
        case "error": throw OpenAIError.responseFailed
        default: break
        }
        text = parts.keys.sorted().flatMap { index in
            // phase is optional. Ordinary public assistant text streams as a
            // provisional preview; a later commentary phase removes it again.
            // Reasoning and function-call items are never answer text.
            guard let item = items[index], item.type == "message", item.phase != "commentary" else { return [String]() }
            return (parts[index] ?? [:]).keys.sorted().compactMap { parts[index]?[$0] }
        }.joined(separator: "\n")
        guard text.utf8.count <= 64_000 else { throw OpenAIError.inputLimit }
        return text == previous ? nil : text
    }
    func finish() throws -> [String: Any] {
        guard let terminalResponse else { throw OpenAIError.responseIncomplete }
        return terminalResponse
    }
}
