import Foundation

/// Only explicit file commands bypass screenshots. Pointed/selected objects
/// still need their visual evidence; questions never prefetch private folders.
enum FileAgentIntent {
    static func isDirectFileTask(_ text: String) -> Bool {
        let value = normalized(text)
        guard !["как ", "почему ", "зачем ", "how ", "why ", "explain ", "не ", "don't ", "do not "]
            .contains(where: value.hasPrefix) else { return false }
        let commands = ["перемести", "перенеси", "переложи", "убери", "разложи", "собери", "организуй", "создай", "верни", "move ", "organize ", "put ", "create ", "restore ", "undo "]
        let subjects = ["файл", "папк", "документ", "ярлык", "files", "file ", "folder", "documents", "desktop", "downloads"]
        let pointing = ["курсор", "обвел", "обвожу", "выделен", "вот эту", "вот эти", "вот этот", "на экране", "cursor", "circled", "selected", "this one", "these ones", "on screen"]
        return commands.contains(where: value.hasPrefix)
            && subjects.contains(where: value.contains)
            && !pointing.contains(where: value.contains)
    }

    static func prefetchLocation(_ text: String) -> FileAgentLocation? {
        guard isDirectFileTask(text) else { return nil }
        let value = normalized(text)
        guard ["перемести", "перенеси", "переложи", "убери", "разложи", "организуй", "move ", "organize ", "put "]
            .contains(where: value.hasPrefix) else { return nil }
        let mentions: [(FileAgentLocation, Bool, Bool)] = [
            (.desktop, value.contains("рабоч") || value.contains("desktop") || value.contains("со стола"),
             ["с рабочего стола", "со стола", "from desktop", "from the desktop", "from my desktop"].contains(where: value.contains)),
            (.downloads, value.contains("загруз") || value.contains("downloads"),
             ["из загруз", "из папки загруз", "from downloads", "from the downloads"].contains(where: value.contains)),
            (.documents, ["из документ", "папки документы", "папку документы", "from documents", "to documents"].contains(where: value.contains),
             ["из документ", "из папки документ", "from documents", "from the documents"].contains(where: value.contains))
        ]
        if let explicit = mentions.first(where: { $0.2 }) { return explicit.0 }
        let unique = mentions.filter { $0.1 }
        return unique.count == 1 ? unique[0].0 : nil
    }

    private static func normalized(_ text: String) -> String {
        var value = text.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        value = value.replacingOccurrences(of: #"^(?:doppiko|доппико)\b[\s,.:—-]*"#, with: "", options: .regularExpression)
        for prefix in ["пожалуйста, ", "пожалуйста ", "please ", "can you ", "could you "] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
        }
        return value
    }
}
