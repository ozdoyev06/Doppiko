import Foundation

/// A small local launcher intent, not another LLM routing request.
enum KomekCommand {
    static func matches(_ text: String) -> Bool {
        let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let normalized = text.lowercased().components(separatedBy:separators).filter { !$0.isEmpty }.joined(separator:" ")
        let names: Set<String> = ["komek","komek ai","комек","комек аи","комек ай","көмек","көмек аи"]
        if names.contains(normalized) { return true }
        for verb in ["открой","открыть","запусти","запустить","включи","open","launch","start"] {
            let prefix = verb + " "
            if normalized.hasPrefix(prefix), names.contains(String(normalized.dropFirst(prefix.count))) { return true }
        }
        return false
    }
}
