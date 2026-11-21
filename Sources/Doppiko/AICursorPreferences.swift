import CoreGraphics
import Foundation

enum AICursorStyle: String, Codable, CaseIterable, Identifiable {
    case cursor, bird, soft, dot
    var id: String { rawValue }
    func title(in language: AppLanguage) -> String {
        switch self {
        case .cursor: return language.text("Marker", "Метка")
        case .bird: return language.text("Bird", "Птичка")
        case .soft: return language.text("Soft", "Мягкий")
        case .dot: return language.text("Dot", "Точка")
        }
    }
}

enum AICursorSize: String, Codable, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var scale: CGFloat {
        switch self { case .small: return 0.60; case .medium: return 1; case .large: return 1.28 }
    }
    var title: String {
        switch self { case .small: return "S"; case .medium: return "M"; case .large: return "L" }
    }
}

enum AICursorControlMode: String, Codable, CaseIterable, Identifiable {
    case assistant, system
    // Decode older installations without restoring the old AX-only mode.
    // Kept as a source-compatible alias for older diagnostics and clients.
    case independent

    static let allCases: [AICursorControlMode] = [.assistant, .system]
    var id: String { rawValue }
    var normalized: AICursorControlMode { self == .independent ? .assistant : self }
    var showsAssistantPointer: Bool { normalized == .assistant }

    /// Both appearances dispatch real mouse/keyboard events, behind the same
    /// Accessibility permission gate. A visual pointer is not a second HID
    /// mouse and must never be routed through the old, limited AX-only helper.
    var usesSystemInput: Bool { true }

    func title(in language: AppLanguage) -> String {
        normalized == .assistant
            ? language.text("Doppiko pointer", "Курсор Doppiko")
            : language.text("System pointer", "Системная мышь")
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        let rawValue = try value.decode(String.self)
        guard let mode = Self(rawValue: rawValue) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown pointer appearance")
        }
        self = mode.normalized
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(normalized.rawValue)
    }
}

/// Pointer appearance does not grant input permission. Accessibility and
/// computer-action consent remain owned by the controller in either mode.
struct AICursorPreferences: Codable, Equatable {
    var style: AICursorStyle = .cursor
    var size: AICursorSize = .small
    var showsCaptions = true
    var controlMode: AICursorControlMode = .assistant

    var showsAssistantPointer: Bool { controlMode.showsAssistantPointer }
    var usesSystemInput: Bool { controlMode.usesSystemInput }

    init(style: AICursorStyle = .cursor, size: AICursorSize = .small,
         showsCaptions: Bool = true, controlMode: AICursorControlMode = .assistant) {
        self.style = style; self.size = size
        self.showsCaptions = showsCaptions; self.controlMode = controlMode.normalized
    }

    private enum CodingKeys: String, CodingKey { case style, size, showsCaptions, controlMode }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(style: (try? values.decode(AICursorStyle.self, forKey: .style)) ?? .cursor,
                  size: (try? values.decode(AICursorSize.self, forKey: .size)) ?? .small,
                  showsCaptions: (try? values.decode(Bool.self, forKey: .showsCaptions)) ?? true,
                  controlMode: (try? values.decode(AICursorControlMode.self, forKey: .controlMode)) ?? .assistant)
    }
}

enum AICursorCaptionKind { case action, speech, result }

enum AICursorCaptionPolicy {
    static func text(_ value: String) -> String {
        // Keep one short line. This is display data, never another AI request.
        let clean = value.unicodeScalars.prefix(512).map { scalar -> String in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return " " }
            if CharacterSet.controlCharacters.contains(scalar) { return "" }
            return String(scalar)
        }.joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clean.count > 42 ? String(clean.prefix(41)) + "…" : clean
    }
    static func duration(for kind: AICursorCaptionKind) -> TimeInterval {
        switch kind { case .action: return 1.8; case .speech: return 3; case .result: return 2.4 }
    }
}

/// Quartz coordinates throughout. The cursor tip never shifts when a caption
/// appears or flips to the other side of an edge; only its window grows.
struct AICursorPresentationLayout: Equatable {
    let frame: CGRect
    let tip: CGPoint
    let captionFrame: CGRect?

    static func make(at point: CGPoint, display: CGRect, scale: CGFloat,
                     captionWidth: CGFloat?) -> AICursorPresentationLayout {
        let glyph = CGRect(x: point.x - 4, y: point.y - 4, width: 39 * scale + 8, height: 43 * scale + 8)
        var caption: CGRect?
        if let width = captionWidth, width > 0, display.width > 24 {
            let width = min(max(24, width), min(220, display.width - 16))
            let right = point.x + 35 * scale + 10
            let desiredX = right + width <= display.maxX - 8 ? right : point.x - width - 12
            let x = min(max(display.minX + 8, desiredX), display.maxX - width - 8)
            let y = min(max(display.minY + 8, point.y + 13 * scale), display.maxY - 30)
            caption = CGRect(x: x, y: y, width: width, height: 22)
        }
        let frame = (caption.map { glyph.union($0) } ?? glyph).insetBy(dx: -38, dy: -38)
        return .init(frame: frame,
                     tip: CGPoint(x: point.x - frame.minX, y: point.y - frame.minY),
                     captionFrame: caption.map { $0.offsetBy(dx: -frame.minX, dy: -frame.minY) })
    }
}
