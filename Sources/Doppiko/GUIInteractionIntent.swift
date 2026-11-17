import Foundation

/// Routing only: recognizing an input request never authorizes an action.
/// Read-only research needs a concrete UI target for ambiguous verbs such as
/// select/add/change; a compound app launch must retain all later commands.
enum GUIInteractionIntent {
    static func requestsInput(_ request: String) -> Bool { containsCommand(request, requiresUITarget: true) }
    static func hasAdditionalLaunchCommand(_ request: String) -> Bool { containsCommand(request, requiresUITarget: false) }

    static func requestsGuidanceOnly(_ request: String) -> Bool {
        let text = normalized(request)
        let guidance = #"^(?:(?:пожалуйста|сначала|please)\s+)?(?:как\b|почему\b|объясни(?:ть)?\b|расскажи\b|научи\b|покажи\s+как\b|дай\s+(?:план|инструкц)|составь\s+(?:план|инструкц)|напиши\s+(?:план|инструкц)|опиши\s+(?:план|следующ|шаг)|что\s+ты\s+будешь\s+делать|how\b|why\b|explain\b|describe\s+(?:a\s+)?(?:plan|next\s+steps)|tell\s+me\s+how\b|give\s+me\s+(?:a\s+)?(?:plan|instructions)|write\s+(?:a\s+)?plan|what\s+will\s+you\s+do)"#
        guard text.range(of: guidance, options: .regularExpression) != nil else { return false }
        let execution = #"(?:\bи|\bзатем|\bпотом|\band|\bthen)\s+(?:(?:сразу|теперь|now)\s+)?(?:выполни|сделай|реализуй|execute|do\s+it|implement)(?!\p{L})"#
        return text.range(of: execution, options: .regularExpression) == nil
    }

    private static func containsCommand(_ request: String, requiresUITarget: Bool) -> Bool {
        guard !requestsGuidanceOnly(request) else { return false }
        var text = normalized(request)
        for pattern in [#"(?s)```.*?(?:```|$)"#, #"`[^`\n]*`|«[^»]*»|“[^”]*”|\"[^\"\n]*\""#, #"https?://[^\s<>]+"#] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        let direct = #"(?:нажми(?:те)?|нажимай(?:те)?|нажать|кликни(?:те)?|кликнуть|щелкни(?:те)?|введи(?:те)?|вводи(?:те)?|ввести|впиши(?:те)?|заполни(?:те)?|заполнить|прокрути(?:те)?|прокрутить|пролистай(?:те)?|перетащи(?:те)?|перетащить|скачай(?:те)?|приблизь(?:те)?|отдали(?:те)?|увеличь(?:те)?|уменьши(?:те)?|масштабируй(?:те)?|обведи(?:те)?|click|press|type|fill|scroll|drag|download|zoom|annotate|highlight|circle)"#
        let conditional = #"(?:покажи(?:те)?|show|выбери(?:те)?|выбрать|добавь(?:те)?|добавить|измени(?:те)?|изменить|поменяй(?:те)?|select|choose|add|change)"#
        let otherLaunchCommand = #"(?:сохрани(?:те)?|перемести(?:те)?|переименуй(?:те)?|удали(?:те)?|закрой(?:те)?|нарисуй(?:те)?|поверни(?:те)?|увеличь(?:те)?|отправь(?:те)?|отправить|save|move|rename|delete|close|draw|rotate|zoom|send|submit)"#
        let verb = requiresUITarget ? "(?:" + direct + "|" + conditional + ")"
            : "(?:" + direct + "|" + conditional + "|" + otherLaunchCommand + ")"
        guard let expression = try? NSRegularExpression(pattern: "(?<!\\p{L})" + verb + "(?!\\p{L})") else { return false }
        let uiReference = #"(?<!\p{L})(?:график\p{L}*|паттерн\p{L}*|курсор\p{L}*|chart\p{L}*|pattern\p{L}*|cursor\p{L}*|кнопк\p{L}*|поле|поля|полю|меню|индикатор\p{L}*|настройк\p{L}*|вкладк\p{L}*|переключател\p{L}*|галочк\p{L}*|флаж\p{L}*|чекбокс\p{L}*|панел\p{L}*|пункт\p{L}*|контакт\p{L}*|button\p{L}*|field\p{L}*|menu\p{L}*|indicator\p{L}*|setting\p{L}*|tab\p{L}*|dropdown\p{L}*|checkbox\p{L}*|toggle\p{L}*|toolbar\p{L}*|dialog\p{L}*|option\p{L}*|rsi|macd)(?!\p{L})"#
        let hasUIReference = text.range(of: uiReference, options: .regularExpression) != nil
        let clauses = text.replacingOccurrences(of: #"\s+(?:но|а|but|instead)\s+"#, with: ";", options: .regularExpression)
            .components(separatedBy: CharacterSet(charactersIn: ".!?;,\n"))
        for clause in clauses {
            for match in expression.matches(in: clause, range: NSRange(clause.startIndex..., in: clause)) {
                guard let range = Range(match.range, in: clause) else { continue }
                let prefix = String(clause[..<range.lowerBound])
                let negative = #"(?<!\p{L})(?:не|никогда|don't|dont|do\s+not|never|not)(?!\p{L})"#
                if prefix.range(of: negative, options: .regularExpression) != nil { continue }
                let matched = String(clause[range])
                let suffix = String(clause[range.upperBound...])
                if matched == "type", suffix.range(of: #"^\s+of\b"#, options: .regularExpression) != nil { continue }
                if matched == "press", suffix.range(of: #"^\s+release\b"#, options: .regularExpression) != nil { continue }
                if !requiresUITarget || hasUIReference || matched.range(of: "^" + direct + "$", options: .regularExpression) != nil { return true }
            }
        }
        return false
    }

    private static func normalized(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "ё", with: "е").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
