import Foundation

/// A local excerpt of the accepted answer: no second model request and no
/// invented summary. The complete answer remains available in the chat.
enum SpokenReplyPolicy {
    static let preferredCharacters = 220
    static let maximumCharacters = 320

    /// Point tool cues are already length-bounded. Preserve all their sentences in any script.
    static func pointCue(_ raw: String) -> String {
        String(cleanedText(raw).prefix(maximumCharacters))
    }

    static func text(_ raw: String) -> String {
        let clean = cleanedText(raw)
        guard !clean.isEmpty else { return "" }
        let characters = Array(clean)
        let ends = sentenceEnds(characters)
        if let first = ends.first, first <= maximumCharacters {
            let end = ends.count > 1 && ends[1] <= preferredCharacters ? ends[1] : first
            return String(characters[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if clean.count <= maximumCharacters { return clean }
        return wordBoundedExcerpt(characters)
    }

    /// Keep readable labels while removing code, links and citation markup.
    static func cleanedText(_ raw: String) -> String {
        var result = String(raw.prefix(64_000))
        for (pattern, replacement) in [
            (#"(?s)```.*?(?:```|$)|~~~.*?(?:~~~|$)"#, " "),
            (#"!?\[([^\]]+)\]\([^)]*\)"#, "$1"),
            (#"https?://\S+|www\.\S+"#, " "),
            (#"【[^】]*】|\[\d+(?:[,\s–-]+\d+)*\]"#, " "),
            (#"(?m)^\s{0,3}(?:#{1,6}\s+|[-*+]\s+|\d+[.)]\s+)"#, ""),
            (#"\*\*|__|`"#, ""),
            (#"\s+"#, " ")
        ] {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sentenceEnds(_ characters: [Character]) -> [Int] {
        let terminals: Set<Character> = [".", "!", "?", "…"]
        let closers: Set<Character> = ["\"", "'", "»", "”", "’", "“", ")", "]"]
        var ends: [Int] = []
        var index = 0
        while index < characters.count {
            guard terminals.contains(characters[index]) else { index += 1; continue }
            if characters[index] == ".", index > 0, index + 1 < characters.count,
               characters[index - 1].isNumber, characters[index + 1].isNumber {
                index += 1; continue // 3.14, dates and version numbers are not sentence endings.
            }
            var end = index + 1
            while end < characters.count && (terminals.contains(characters[end]) || closers.contains(characters[end])) { end += 1 }
            guard end == characters.count || characters[end].isWhitespace else { index = end; continue }
            if characters[index] == ".", end == index + 1, isAbbreviation(characters, before: index, after: end) {
                index = end; continue
            }
            ends.append(end)
            if ends.count == 2 { break }
            index = end
        }
        return ends
    }

    private static func isAbbreviation(_ characters: [Character], before dot: Int, after end: Int) -> Bool {
        var next = end
        while next < characters.count && characters[next].isWhitespace { next += 1 }
        guard next < characters.count else { return false }
        var start = dot
        while start > 0 && characters[start - 1].isLetter { start -= 1 }
        let word = String(characters[start..<dot])
        let abbreviations: Set<String> = ["г", "ул", "д", "кв", "им", "рис", "стр", "см", "напр", "др", "т", "е", "п", "к", "проф", "доц", "акад", "mr", "mrs", "ms", "dr", "prof", "vs"]
        if abbreviations.contains(word.lowercased()) {
            // A measurement at sentence end is complete: “Длина — 2.5 см.”
            var previous = start
            while previous > 0 && characters[previous - 1].isWhitespace { previous -= 1 }
            if ["г", "см"].contains(word.lowercased()), previous > 0, characters[previous - 1].isNumber {
                return characters[next].isLowercase
            }
            return true
        }
        // Preserve names such as “А. С. Пушкин” as a single phrase.
        return word.count == 1 && word.first?.isUppercase == true && characters[next].isUppercase
    }

    private static func wordBoundedExcerpt(_ characters: [Character]) -> String {
        let prefix = String(characters.prefix(maximumCharacters - 1))
        guard let boundary = prefix.lastIndex(where: { $0.isWhitespace }) else { return "…" }
        var excerpt = String(prefix[..<boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
        // If the unit was outside the boundary, drop its number as well rather
        // than reading a detached or misleading measurement. Grouped numbers
        // (“1 234,56 кг”) are removed together.
        while let last = excerpt.split(whereSeparator: \.isWhitespace).last,
              last.range(of: #"^[+−-]?\d+(?:[.,]\d+)*(?:[%°])?$"#, options: .regularExpression) != nil {
            excerpt.removeLast(last.count)
            excerpt = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        excerpt = excerpt.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:–-")))
        return excerpt + "…"
    }
}
