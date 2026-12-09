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

    static func formattedChatText(_ text: String, citations: [AICitation]) -> AttributedString {
        var result = ChatPresentation.text(text)
        var seen = Set<URL>()
        var index = 0
        for citation in citations.prefix(64) {
            guard let url = citation.validatedURL, seen.insert(url).inserted else { continue }
            index += 1
            if index == 1 { result += AttributedString("\n") }
            var reference = AttributedString(" [\(index)]")
            reference.link = url
            result += reference
        }
        return result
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

/// Only classified, public assistant message text can reach spoken output.
/// An omitted phase is a normal public message, never a reasoning item.
struct AISpeechTextUpdate: Equatable {
    enum Phase: String { case unphased, commentary, finalAnswer = "final_answer" }
    let requestID: UUID
    let itemID: String
    let phase: Phase
    let text: String
    let isItemComplete: Bool
}

/// Public speech and validated drawing previews are disposable. All tool
/// calls are decoded and executed atomically from the terminal response.
struct ResponseStreamAccumulator {
    private let requestID: UUID
    private var canvasItem: (index: Int, id: String)?
    private var canvasStream = CanvasShapeStream()
    private var dataLines: [String] = []
    private var eventBytes = 0
    private var items: [Int: (type: String, phase: String, id: String)] = [:]
    private var parts: [Int: [Int: String]] = [:]
    private var speechParts: [Int: [Int: String]] = [:]
    private var speechUpdates: [AISpeechTextUpdate] = []
    private(set) var text = ""
    private(set) var terminalResponse: [String: Any]?
    private(set) var eventCount = 0

    init(requestID: UUID = UUID()) { self.requestID = requestID }

    mutating func takePublicSpeechUpdates() -> [AISpeechTextUpdate] {
        let result = speechUpdates
        speechUpdates.removeAll(keepingCapacity: true)
        return result
    }

    mutating func consume(line incoming: String, previewCanvas: (([CanvasShape]) -> Void)? = nil) throws -> String? {
        let line = incoming.hasSuffix("\r") ? String(incoming.dropLast()) : incoming
        if line.hasPrefix("data:") {
            let value = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            eventBytes += value.utf8.count
            guard eventBytes <= 2_000_000 else { throw OpenAIError.inputLimit }
            dataLines.append(value)
        } else if line.isEmpty { return try flush(previewCanvas: previewCanvas) }
        return nil
    }
    mutating func flush(previewCanvas: (([CanvasShape]) -> Void)? = nil) throws -> String? {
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
            items[index] = (item["type"] as? String ?? "", item["phase"] as? String ?? items[index]?.phase ?? "",
                            item["id"] as? String ?? items[index]?.id ?? "output_\(index)")
            if item["phase"] as? String == "commentary" { parts.removeValue(forKey: index) }
            let complete = event["type"] as? String == "response.output_item.done"
            if !complete, previewCanvas != nil, item["type"] as? String == "function_call",
               item["name"] as? String == "canvas_action", let id = item["id"] as? String {
                canvasItem = (index, id)
                canvasStream = CanvasShapeStream()
            }
            if complete, canvasItem?.index == index { canvasItem = nil }
            if complete, let content = item["content"] as? [[String: Any]] {
                guard content.count <= 64 else { throw OpenAIError.inputLimit }
                var completed: [Int: String] = [:]
                for (offset, part) in content.enumerated() where part["type"] as? String == "output_text" {
                    if let value = part["text"] as? String {
                        guard value.utf8.count <= 64_000 else { throw OpenAIError.inputLimit }
                        completed[offset] = value
                    }
                }
                speechParts[index] = completed
            }
            try publishSpeech(index: index, complete: complete)
        case "response.function_call_arguments.delta":
            if let previewCanvas, let canvasItem, event["output_index"] as? Int == canvasItem.index,
               event["item_id"] as? String == canvasItem.id, let delta = event["delta"] as? String,
               let shapes = canvasStream.consume(delta) { previewCanvas(shapes) }
            return nil
        case "response.output_text.delta", "response.refusal.delta":
            guard let index = event["output_index"] as? Int, let content = event["content_index"] as? Int,
                  index >= 0, index < 256, content >= 0, content < 64,
                  let delta = event["delta"] as? String else { throw OpenAIError.invalidResponse }
            guard let item = items[index], item.type == "message" else { return nil }
            if event["type"] as? String == "response.output_text.delta" {
                let spoken = speechParts[index]?[content] ?? ""
                guard spoken.utf8.count + delta.utf8.count <= 64_000 else { throw OpenAIError.inputLimit }
                speechParts[index, default: [:]][content] = spoken + delta
                try publishSpeech(index: index, complete: false)
            }
            guard item.phase != "commentary" else { return nil }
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

    private mutating func publishSpeech(index: Int, complete: Bool) throws {
        guard let item = items[index], item.type == "message" else { return }
        let phase: AISpeechTextUpdate.Phase
        switch item.phase {
        case "": phase = .unphased
        case "commentary": phase = .commentary
        case "final_answer": phase = .finalAnswer
        default: return
        }
        let text = (speechParts[index] ?? [:]).keys.sorted().compactMap { speechParts[index]?[$0] }.joined(separator: "\n")
        guard text.utf8.count <= 64_000 else { throw OpenAIError.inputLimit }
        guard !text.isEmpty else { return }
        if speechUpdates.count >= 64 { speechUpdates.removeFirst() }
        speechUpdates.append(.init(requestID: requestID, itemID: item.id, phase: phase,
                                   text: text, isItemComplete: complete))
    }
}
