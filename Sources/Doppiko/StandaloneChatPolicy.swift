import Foundation

/// A complete greeting/connection check does not authorize resuming an old task.
enum StandaloneChatPolicy {
    static func matches(_ request: String) -> Bool {
        let normalized = request.lowercased().replacingOccurrences(of: "ё", with: "е")
            .unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : " " }
            .joined().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !normalized.isEmpty, normalized.count <= 160 else { return false }
        let allowed: Set<String> = [
            "привет", "привет проверка", "здравствуй", "здравствуйте", "алло", "доброе утро", "добрый день", "добрый вечер", "как дела",
            "доппико", "допико", "проверка", "проверка связи", "проверка голоса", "проверка микрофона",
            "проверяю связь", "проверяю голос", "проверяю микрофон", "тест", "раз два", "раз два три",
            "ты меня слышишь", "меня слышно", "вы меня слышите", "ты работаешь", "спасибо", "благодарю",
            "hello", "hi", "hey", "doppiko", "good morning", "good evening", "how are you", "testing",
            "testing the microphone", "testing the mic", "testing audio", "testing the connection",
            "can you hear me", "do you hear me", "thank you", "thanks"
        ]
        if allowed.contains(normalized) { return true }

        // Greetings followed by a complete, low-risk social turn are still
        // chat. Keep this deliberately narrow: a greeting before a real task
        // ("hi, open Calculator", "привет, проверь экран") must enter the
        // agent route, while "Привет, как дела?" must not wake desktop tools.
        let greetings = ["привет", "здравствуй", "здравствуйте", "доброе утро",
                         "добрый день", "добрый вечер", "алло", "hello", "hi", "hey"]
        let socialTurns: Set<String> = [
            "как дела", "как ты", "как вы", "как настроение", "что нового",
            "ты меня слышишь", "меня слышно", "вы меня слышите",
            "how are you", "what is up", "whats up", "can you hear me", "do you hear me"
        ]
        return greetings.contains { greeting in
            guard normalized.hasPrefix(greeting + " ") else { return false }
            let suffix = String(normalized.dropFirst(greeting.count + 1))
            return socialTurns.contains(suffix)
        }
    }

    static let instructions = """
    This complete turn is only a greeting or voice connection check. Answer the current utterance naturally in one short sentence. A received transcript confirms recognition, not a hardware diagnosis. Earlier tasks are not being resumed. Do not promise later work, inspect the screen, access memory, browse, or mention internal tools. Use the user's requested language.
    """
}
