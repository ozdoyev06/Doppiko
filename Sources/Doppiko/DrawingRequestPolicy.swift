import Foundation

/// An explicit drawing destination wins over the kind of artwork requested.
/// Mentioning a visible reference or a Desktop file is not overlay placement.
enum DrawingRequestPolicy {
    static func usesScreenOverlay(_ request: String) -> Bool {
        let text = request.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard matches(intent, in: text).first != nil else { return false }

        // A dedicated document or exported image remains an artwork request,
        // even if the request also mentions the screen or Desktop folder.
        for destination in matches(separateDestination, in: text) {
            if !isNegated(before: destination.lowerBound, in: text) { return false }
        }
        if matches(fileDestination, in: text).first != nil
            || matches(#"(?<!\p{L})(?:в\s+файл\p{L}*|(?:as|into|in)\s+(?:an?\s+|the\s+)?file)(?!\p{L})"#, in: text).first != nil {
            return false
        }

        let actions = matches(drawingAction, in: text)
        return matches(overlayPlacement, in: text).contains { placement in
            guard !isNegated(before: placement.lowerBound, in: text) else { return false }
            let action = actions.last { $0.upperBound <= placement.lowerBound }
            if let action, isNegated(before: action.lowerBound, in: text) { return false }
            let start = action?.upperBound ?? text.startIndex
            let context = String(text[start..<placement.lowerBound])
            // Scope references to this placement, so a later explicit request
            // to draw on the desktop can still use a visible reference.
            guard matches(reference, in: context).isEmpty else { return false }
            let after = String(text[placement.upperBound...])
            return matches(depictedDevice, in: after).isEmpty
        }
    }

    private static let drawingAction = #"(?<!\p{L})(?:нарис\p{L}*|рису\p{L}*|рисов\p{L}*|изобраз\p{L}*|срис\p{L}*|помет\p{L}*|отмет\p{L}*|обвед\p{L}*|подчерк\p{L}*|выдел\p{L}*|начерт\p{L}*|напиш\p{L}*|созда\p{L}*|draw\p{L}*|sketch\p{L}*|paint\p{L}*|annotat\p{L}*|mark\p{L}*|circle\p{L}*|outlin\p{L}*|highlight\p{L}*|underlin\p{L}*|scribbl\p{L}*|doodl\p{L}*|write|create|make)(?!\p{L})"#
    private static let intent = drawingAction + #"|(?<!\p{L})(?:рисунк\p{L}*|рисунок|портрет\p{L}*|пометк\p{L}*|стрелк\p{L}*|надпис\p{L}*|иллюстраци\p{L}*|portrait\p{L}*|illustration\p{L}*|artwork|arrow\p{L}*|annotation\p{L}*)(?!\p{L})"#
    private static let overlayPlacement = #"(?<!\p{L})(?:(?:на|поверх)\s+(?:(?:моем|моих|этом|этих|текущем|текущих|самом|всем)\s+)?(?:рабочем\s+столе|рабочий\s+стол|экране?|экрана|обоях|обои|обоев)|(?:on(?:to)?|over|across)[ -](?:(?:the|my|current|visible|entire)\s+)?(?:desktop|screen|wallpaper))(?!\p{L})"#
    private static let separateDestination = #"(?<!\p{L})(?:(?:отдельн\p{L}*|нов\p{L}*|чист\p{L}*)\s+(?:холст\p{L}*|окн\p{L}*|документ\p{L}*)|отдельн\p{L}*\s+(?:картинк\p{L}*|изображени\p{L}*)|(?:на|в)\s+холсте|(?:separate|new|blank|dedicated)\s+(?:canvas|window|document|image\s+file|picture\s+file)|(?:on|in)\s+(?:(?:a|the)\s+)?canvas|(?:как|в\s+виде)\s+(?:картинк\p{L}*|изображени\p{L}*|рисунк\p{L}*)?\s*файл\p{L}*|(?:as\s+(?:an?\s+)?)?(?:image|picture|artwork)\s+file|(?:картинк\p{L}*|изображени\p{L}*|рисунк\p{L}*)[ -]файл\p{L}*|(?:as\s+(?:an?\s+)?|в\s+(?:формате\s+)?)(?:png|jpe?g|webp|svg|pdf)(?!\p{L}))"#
    private static let fileDestination = #"(?<!\p{L})(?:сохран\p{L}*|экспорт\p{L}*|save|export)\s+[^.!?;]{0,140}(?:файл\p{L}*|картинк\p{L}*|изображени\p{L}*|рисунок|рабоч\p{L}*\s+стол\p{L}*|desktop|file|png|jpe?g|webp|svg|pdf)(?!\p{L})"#
    private static let reference = #"(?<!\p{L})(?:по\s+(?:образцу|примеру|картинке|изображению|фотографии|фото|эскизу)|на\s+основе|как\s+(?:на|то[тйа]?)|котор\p{L}*|показан\p{L}*|изображен\p{L}*|открыт\p{L}*|видн\p{L}*|срис\p{L}*|based\s+on|using|from|like|reference|example|shown|displayed|visible)(?!\p{L})"#
    private static let depictedDevice = #"^\s+(?:(?:моего|своего|этого|a|the)\s+)?(?:телефон\p{L}*|смартфон\p{L}*|планшет\p{L}*|(?:of\s+(?:(?:a|the|my)\s+)?)?(?:phone|smartphone|tablet))(?!\p{L})"#

    private static func isNegated(before index: String.Index, in text: String) -> Bool {
        let prefix = String(text[..<index].suffix(48))
        return prefix.range(of: #"(?<!\p{L})(?:не|not|don't|do\s+not)(?:\s+(?:надо|нужно|нужен|нужна|нужны|в|на|in|on|an?|the|прямо|directly))*\s*$"#,
                            options: .regularExpression) != nil
    }

    private static func matches(_ pattern: String, in text: String) -> [Range<String.Index>] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) }
    }
}
