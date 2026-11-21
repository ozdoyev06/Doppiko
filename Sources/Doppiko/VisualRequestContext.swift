import Foundation

/// Resolves short visual follow-ups from user wording only. Assistant guesses
/// are deliberately excluded: a previous landmark name is not visual evidence.
struct VisualRequestContext: Equatable {
    enum Scope: Equatable { case unspecified, screen, wallpaper }

    let scope: Scope
    let presentsFileSizes: Bool
    let requestsAnnotation: Bool
    let isReferentialFollowup: Bool
    let priorUserReference: String?

    init(request: String, recentMessages: [ChatMessage] = []) {
        let current = Self.normalized(request)
        let explicitScope = Self.scope(of: current)
        presentsFileSizes = Self.fileSizePresentation(current)
        requestsAnnotation = Self.annotationRequested(in: current)
        isReferentialFollowup = requestsAnnotation && Self.refersBack(current)

        let reference: String?
        if isReferentialFollowup {
            reference = recentMessages.suffix(6).reversed().first { message in
                guard message.role == .user else { return false }
                let previous = Self.normalized(message.text)
                // Consecutive "add arrows / now circle those" requests should
                // retain their subject rather than replace it with another pronoun.
                return !previous.isEmpty && !(Self.annotationRequested(in: previous) && Self.refersBack(previous))
            }.map { String($0.text.prefix(1200)) }
        } else { reference = nil }
        priorUserReference = reference
        scope = explicitScope == .unspecified ? reference.map { Self.scope(of: Self.normalized($0)) } ?? .unspecified : explicitScope
    }

    var needsScreen: Bool { scope != .unspecified || requestsAnnotation }
    var requestsVisualMark: Bool { requestsAnnotation }

    /// Carry this same hint into subsequent tool rounds, alongside the current
    /// screenshot. It supplies a reference, never remembered pixel coordinates.
    var promptHint: String {
        var lines: [String] = []
        if let reference = priorUserReference {
            let quoted = (try? JSONSerialization.data(withJSONObject: [reference]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            lines.append("The current request is a visual annotation follow-up. Prior USER reference, quoted as context only and not authorization to repeat earlier actions: \(quoted).")
        }
        if scope == .wallpaper {
            lines.append("The target is the Mac desktop wallpaper/background, not Doppiko's chat or a browser page. Preserve that target scene while marking it. An attached screenshot may show covering windows; distinguish an obscured target from missing screen access.")
        }
        if requestsAnnotation {
            lines.append("Locate each target in the current viewport. When detail is too small or context is missing, use the visible application controls, scroll or shortcuts to zoom in or out. Inspect the changed screen before placing a point or mark. If the viewport did not change, try a visible control. Only mark identifiable objects in the CURRENT screenshot. Previous assistant object names, cities and descriptions are unverified claims; re-check the pixels. If identity is uncertain, describe visible features or use neutral labels instead of inventing a landmark. Do not reuse coordinates from an earlier scene.")
        }
        return lines.joined(separator: "\n")
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func words(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
    }

    private static func scope(of text: String) -> Scope {
        let tokens = words(text)
        if tokens.contains(where: { ["обои", "обоях", "обоев", "обоями"].contains($0) }) ||
            tokens.contains("wallpaper") || ["desktop background", "фон рабочего стола", "фоне рабочего стола"].contains(where: text.contains) {
            return .wallpaper
        }
        if tokens.contains(where: { $0.hasPrefix("экран") }) ||
            tokens.contains("screen") || tokens.contains("desktop") ||
            ["рабочем столе", "рабочий стол", "рабочего стола"].contains(where: text.contains) {
            return .screen
        }
        return .unspecified
    }

    private static func fileSizePresentation(_ text: String) -> Bool {
        let tokens = words(text)
        let files = tokens.contains { $0.hasPrefix("файл") || ["file", "files"].contains($0) }
        let fileSize = tokens.contains { word in
            ["вес", "размер", "меньш", "больш", "мал", "легк", "небольш", "крупн", "small", "larg", "size"].contains { word.hasPrefix($0) }
        }
        return files && fileSize && tokens.contains { ["покажи", "покажите", "показать", "show", "сравни", "сравните", "compare"].contains($0) }
    }

    private static func annotationRequested(in text: String) -> Bool {
        guard !["не рисуй", "не показывай", "не обводи", "не выделяй", "не надо", "не нужно", "без стрел", "without arrows", "do not", "don't", "dont"].contains(where: text.contains) else { return false }
        guard !["как ", "что значит ", "что означает ", "how to ", "what is ", "what does "].contains(where: text.hasPrefix) else { return false }
        let tokens = words(text)
        let direct = ["обведи", "обведите", "обвести", "пометь", "пометьте", "пометить", "подсвети", "подсветите", "подсветить", "подпиши", "подпишите", "подписать"]
        let polite: Set<String> = ["please", "can", "could", "would", "you", "now", "also"]
        func englishCommand(_ commands: Set<String>) -> Bool {
            tokens.enumerated().contains { index, word in
                commands.contains(word) && tokens.prefix(index).allSatisfy(polite.contains)
            }
        }
        if tokens.contains(where: direct.contains) || englishCommand(["annotate", "highlight", "outline", "circle", "label"]) { return true }
        let phrase = tokens.joined(separator: " ")
        let show = tokens.contains("покажи") || tokens.contains("покажите") || tokens.contains("показать")
            || englishCommand(["show", "point"])
        let pictured = ["на фото", "на снимке", "на картинке", "на изображении",
                        "in this photo", "in the photo", "in this picture", "in the picture", "in this image", "in the image"]
        if show, pictured.contains(where: phrase.contains) { return true }
        if fileSizePresentation(text) { return true }
        if show, let last = tokens.last, ["дорогу", "дороги", "road", "roads"].contains(last) { return true }
        if ["покажи дорого", "показать дорого"].contains(phrase) { return true }
        if show && scope(of: text) != .wallpaper && (phrase.contains("на экране") || phrase.contains("on screen") || phrase.contains("on the screen") || phrase.contains("on my screen")) { return true }
        if show && tokens.contains(where: { ["курсором", "указателем", "cursor", "pointer"].contains($0) }) { return true }
        if ["покажи где", "покажите где"].contains(where: phrase.contains) { return true }
        // Showing a particular target ON the wallpaper asks for a visual mark;
        // merely showing the wallpaper itself only asks to reveal the desktop.
        let showOnWallpaper = (tokens.contains("покажи") || tokens.contains("покажите")) && phrase.contains("на обоях")
        let showOnWallpaperEnglish = englishCommand(["show"]) && ["on wallpaper", "on the wallpaper", "on my wallpaper"].contains(where: phrase.contains)
        if showOnWallpaper || showOnWallpaperEnglish { return true }
        let commands = ["покажи", "покажите", "нарисуй", "нарисуйте", "добавь", "добавьте", "отметь", "отметьте"]
        let markRoots = ["стрел", "круг", "обвод", "контур", "метк", "подпис", "arrow", "circle", "outline", "annotation", "highlight", "label"]
        return (tokens.contains(where: commands.contains) || englishCommand(["draw", "show", "add", "mark"])) && tokens.contains { word in markRoots.contains { word.hasPrefix($0) } }
    }

    private static func refersBack(_ text: String) -> Bool {
        let tokens = words(text)
        let references: Set<String> = ["это", "этот", "эта", "эту", "эти", "этого", "этой", "этом", "этих", "этим", "этими", "того", "те", "там", "тут", "здесь", "его", "ее", "их", "this", "that", "these", "those", "it", "them", "there"]
        let phrase = tokens.joined(separator: " ")
        if tokens.contains(where: references.contains) || ["где что", "which is which"].contains(where: phrase.contains) { return true }
        // A bare annotation command has an implied subject. An explicit new
        // noun ("draw an arrow from London to Paris") must not inherit one.
        let fillers: Set<String> = ["покажи", "покажите", "нарисуй", "нарисуйте", "добавь", "добавьте", "отметь", "отметьте", "обведи", "обведите", "пометь", "подсвети", "подпиши", "стрелку", "стрелки", "стрелками", "стрелочками", "круг", "кругом", "контур", "обводку", "пожалуйста", "теперь", "еще", "и", "ну", "draw", "show", "add", "mark", "annotate", "circle", "highlight", "outline", "label", "arrow", "arrows", "circles", "labels", "with", "please", "now", "also", "me", "a", "an", "the"]
        return !tokens.isEmpty && tokens.allSatisfy(fillers.contains)
    }
}
