import Foundation

/// ASR hints describe the current recording's expected languages and literal
/// app name. They never contain invented commands, UI answer-language choices,
/// screen text, chat history or a synthetic transcript to be copied.
struct TranscriptionContext: Equatable, Sendable {
    let expectedLanguages: [String]
    let keywords: [String]

    init(preferredLanguages: [String] = Locale.preferredLanguages, foregroundApplication: String? = nil) {
        var languages: [String] = []
        for identifier in preferredLanguages {
            guard let code = Self.supportedLanguage(identifier), !languages.contains(code) else { continue }
            languages.append(code)
            if languages.count == 3 { break }
        }
        expectedLanguages = languages
        if let term = foregroundApplication?.trimmingCharacters(in: .whitespacesAndNewlines),
           !term.isEmpty, term.count <= 80, term.utf8.count <= 160,
           !term.unicodeScalars.contains(where: {
               $0 == "<" || $0 == ">" || CharacterSet.controlCharacters.contains($0)
                   || CharacterSet.newlines.contains($0) || $0.properties.generalCategory == .format
           }) {
            keywords = [term]
        } else { keywords = [] }
    }

    private static func supportedLanguage(_ identifier: String) -> String? {
        guard identifier.utf8.count <= 64 else { return nil }
        let normalized = identifier.replacingOccurrences(of: "_", with: "-").lowercased()
        let parts = normalized.split(separator: "-", omittingEmptySubsequences: false)
        guard let primary = parts.first, !primary.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) } }) else {
            return nil
        }
        let aliases = ["nb": "no", "nn": "no", "iw": "he", "in": "id", "fil": "tl"]
        let code = aliases[String(primary)] ?? String(primary)
        // Conservative supported-language subset from the speech-to-text
        // guide. An unknown locale leaves auto-detection enabled instead of
        // sending an invalid or speculative code to the API.
        let supported: Set<String> = [
            "af", "ar", "hy", "az", "be", "bs", "bg", "ca", "zh", "hr", "cs", "da", "nl", "en",
            "et", "fi", "fr", "gl", "de", "el", "he", "hi", "hu", "is", "id", "it", "ja", "kn",
            "kk", "ko", "lv", "lt", "mk", "ms", "mr", "mi", "ne", "no", "fa", "pl", "pt", "ro",
            "ru", "sr", "sk", "sl", "es", "sw", "sv", "tl", "ta", "th", "tr", "uk", "ur", "vi", "cy"
        ]
        return supported.contains(code) ? code : nil
    }
}
