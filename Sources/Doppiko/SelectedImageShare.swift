import AppKit
import ImageIO

enum SelectedImageShareIntent {
    static func matches(_ request: String, hasPointerSelection: Bool = false) -> Bool {
        let text = request.lowercased().replacingOccurrences(of: "ё", with: "е")
        func contains(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        let send = #"(?:отправ(?:ь(?:те)?|ить|им|ляй(?:те)?)|пришли(?:те)?|ски(?:нь(?:те)?|нуть)|пере(?:шли(?:те)?|слать)|пошли(?:те)?|кинь(?:те)?|вышли(?:те)?|поделись|поделитесь|send|share|forward|dm|email)"#
        guard contains(#"\b"# + send + #"\b"#),
              !contains(#"\b(?:не\s+(?:(?:нужно|надо|стоит)\s+)?|do not\s+|don['’]?t\s+|never\s+)"# + send + #"\b"#),
              !contains(#"^\s*(?:как (?:мне |можно )?|how (?:can i|do i|to)\s+)"# + send + #"\b"#) else { return false }
        // Creating new artwork and forwarding text or links have different payloads.
        let art = #"(?:нарисуй(?:те)?|нарисовать|изобрази(?:те)?|сгенерируй(?:те)?|draw|paint|sketch|generate)"#
        if contains(#"\b"# + art + #"\b"#) && !contains(#"(?:не\s+|don't\s+|do not\s+)"# + art + #"\b"#) { return false }
        if contains(#"\b"# + send + #"\s+(?:(?:мне|ему|ей|me|them|the|a)\s+)*(?:сообщени\p{L}*|файл\p{L}*|письмо|message|files?|email|текст|названи\p{L}*|адрес\p{L}*|список|ссылк\p{L}*|описани\p{L}*|text|names?|addresses|list|links?|description)\b"#) { return false }
        if contains(#"\b(?:из (?:папки|загрузок)|from (?:the |my )?(?:folder|downloads)|в finder|in finder|selected files|выделенные файлы)\b"#) { return false }
        let pixels = #"\b(?:скрин\p{L}*|сфот\p{L}*|сним(?:ок|к\p{L}*)|снимай|фот(?:о\p{L}*|к\p{L}*)|screenshots?|screen ?shots?|screen ?captures?)\b"#
        let indicated = #"\b(?:выдел\p{L}*|отме[тч]\p{L}*|обве[лд]\p{L}*|обво[дж]\p{L}*|показыва\p{L}*|показал\p{L}*|указа\p{L}*|курсором|selected|highlighted|circled|pointed|marked|onscreen)\b"#
        let deictic = #"\b(?:вот|это|этим|эти|этот|эту|этих|those|these|this)\b"#
        let visible = #"\b(?:объект\p{L}*|здани\p{L}*|башн\p{L}*|дом\p{L}*|картин\p{L}*|изображени\p{L}*|на экране|building\p{L}*|objects?|towers?|pictures?|images?|on (?:my |the )?screen)\b"#
        let destination = contains(#"\b(?:в|через|via|in|on)\s+(?:telegram|телеграм\p{L}*|whatsapp|ватсап\p{L}*|signal|slack|discord|messages)\b"#)
        return contains(pixels) || contains(indicated) || (contains(deictic) && contains(visible))
            || (hasPointerSelection && (bareDelivery(text) || destination || contains(visible) || contains(#"\b(?:их|это|ему|ей|them|it|these|those|перв\p{L}*|втор\p{L}*|трет\p{L}*|четверт\p{L}*|first|second|third|fourth)\b"#)))
    }

    static func isPointingReply(_ text: String) -> Bool {
        let words = text.lowercased().components(separatedBy:CharacterSet.letters.inverted).filter { !$0.isEmpty }
        let vocabulary: Set<String> = ["ну","да","я","сейчас","показываю","показал","показала","вот","это","этот","эта","эту","эти","и","еще","ещё","объект","объекты","здание","здания","изображение","фото","тут","здесь","смотри","this","that","these","those","one","ones","here","and","look"]
        return words.contains(where:{ ["вот","показываю","этот","эту","эти","this","that","these","those"].contains($0) }) && words.allSatisfy(vocabulary.contains)
    }

    static func caption(_ text: String) -> String? {
        let pattern = #"(?:с\s+подписью|with\s+(?:the\s+|a\s+)?caption)\s*[:—-]?\s*(?:[«“"]([^»”"]+)[»”"]|([^\n]+))"#
        guard let match = (try? NSRegularExpression(pattern:pattern,options:.caseInsensitive))?.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)) else { return nil }
        for i in [1,2] {
            if let range = Range(match.range(at:i),in:text) { return String(text[range]).trimmingCharacters(in:.whitespaces) }
        }
        return nil
    }

    static func bareDelivery(_ request: String) -> Bool {
        let text = request.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return text.range(of: #"^(?:(?:ну|да|тогда|давай(?:те)?|пожалуйста|все|можешь|please|yes|okay|ok|just|go ahead and)\b[\s,.]*)*(?:отправ(?:ь(?:те)?|ить|им|ляй(?:те)?)|скинь(?:те)?|перешли(?:те)?|пришли(?:те)?|вышли(?:те)?|кинь(?:те)?|пошли(?:те)?|send|share|forward)(?:\s+(?:их|это|все|всё|уже|пожалуйста|please|them|these|those|it|all|now))*[\s.!?,]*$"#, options: .regularExpression) != nil
    }

    static func refersToSet(_ text: String) -> Bool {
        bareDelivery(text) || text.lowercased().replacingOccurrences(of:"ё",with:"е").range(of:
            #"\b(?:выделенн\p{L}*|выбранн\p{L}*|отмеченн\p{L}*|обведенн\p{L}*|показанн\p{L}*|показал\p{L}*|обвел\p{L}*|обвёл\p{L}*|подборк\p{L}*|их|ними|них|эти|этих|selected|selection|circled|pointed|marked|them|these|those)\b"#,
            options:.regularExpression) != nil
    }

    static func wantsFreshImage(_ text: String) -> Bool {
        text.lowercased().range(of:#"\b(?:нов(?:ый|ое|ую)|свеж\p{L}*|весь экран|всего экрана|текущ\p{L}* экран\p{L}*|скриншот экрана|whole screen|entire (?:desktop|screen)|full screenshot|new screenshot|current screen)\b"#,options:.regularExpression) != nil
    }

    static func usesSavedSelection(_ text: String) -> Bool {
        if wantsFreshImage(text) { return false }
        if refersToSet(text) || requestsSubset(text,count:0) { return true }
        if text.lowercased().range(of:#"\b(?:отправь(?:те)?|скинь(?:те)?|send|share)\s+(?:(?:все|the|all)\s+)?(?:фото|снимки|изображения|photos|images|pictures)(?:\s+(?:в|через|to|via|in)\s+[^.!?]+)?[.!?\s]*$"#,options:.regularExpression) != nil { return true }
        if matches(text) { return false } // A newly named image is a fresh source request.
        return matches(text,hasPointerSelection:true)
    }

    /// An unqualified send uses the whole visible basket. Descriptive filters must select from its IDs.
    static func requestsSubset(_ text: String, count: Int) -> Bool {
        let minimum = minimumCount(text)
        return (minimum > 1 && minimum < count) || text.lowercased().range(of:
            #"\b(?:только|кроме|лишь|один|одно|одну|перв\p{L}*|втор\p{L}*|трет\p{L}*|четв[её]рт\p{L}*|последн\p{L}*|из (?:них|выбранн\p{L}*|выделенн\p{L}*)|котор\p{L}*\s+(?:слева|справа|выше|ниже)|only|except|just the|first|second|third|fourth|last|one of|leftmost|rightmost)\b|(?:№|#)\s*\d+"#,
            options: .regularExpression) != nil
    }

    /// Resolve unambiguous positional lists against the basket order, not the archive numbers.
    /// The language model handles qualified subjects, ranges and other constructions.
    static func positionalSelection(_ request: String, from ids: [Int]) -> [Int]? {
        let text = request.lowercased().replacingOccurrences(of:"ё",with:"е")
        let ordinal = #"(?:перв(?:ое|ую|ый)|втор(?:ое|ую|ой)|трет(?:ье|ью|ий)|четверт(?:ое|ую|ый)|последн(?:ее|юю|ий)|first|second|third|fourth|last)"#
        let expression = #"\b(?:отправь(?:те)?|скинь(?:те)?|перешли(?:те)?|send|share|forward)\s+(?:(?:только|лишь|only|the)\s+)*("# + ordinal + #"(?:\s*(?:,|и|and)\s*(?:the\s+)?"# + ordinal + #")*)(?:\s+(?:фото|снимки?|изображения|объекты?|objects?|photos?|images?|ones?))?(?:\s+(?:из них|of them))?(?:\s+(?:в|через|to|in|via)\s+[^.!?]+)?[.!?\s]*$"#
        guard let regex = try? NSRegularExpression(pattern:expression),
              let match = regex.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)),
              let range = Range(match.range(at:1),in:text) else { return nil }
        let words = text[range].components(separatedBy:CharacterSet.letters.inverted).filter { !$0.isEmpty }
        var result: [Int] = []
        for word in words {
            let index: Int
            switch word {
            case "и","and","the": continue
            case _ where word.hasPrefix("перв") || word == "first": index = 0
            case _ where word.hasPrefix("втор") || word == "second": index = 1
            case _ where word.hasPrefix("трет") || word == "third": index = 2
            case _ where word.hasPrefix("четверт") || word == "fourth": index = 3
            default: index = ids.count - 1
            }
            guard ids.indices.contains(index) else { return [] }
            if !result.contains(ids[index]) { result.append(ids[index]) }
        }
        return result
    }

    static func minimumCount(_ request: String) -> Int {
        let text = request.lowercased()
        let subject = #"(?:здани\p{L}*|объект\p{L}*|башн\p{L}*|дом(?:а|ов)?|снимк\p{L}*|фото\p{L}*|картин\p{L}*|изображени\p{L}*|скриншот\p{L}*|buildings?|objects?|pictures?|photos?|images?|screenshots?)"#
        let words = text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let numerals = ["два":2,"две":2,"оба":2,"обе":2,"two":2,"both":2,"три":3,"three":3,"четыре":4,"four":4,"пять":5,"five":5]
        var count = 1
        for (index, word) in words.enumerated() {
            guard let n = numerals[word] ?? Int(word), (1...999).contains(n) else { continue }
            if words.dropFirst(index + 1).prefix(3).contains(where: { $0.range(of:"^" + subject + "$",options:.regularExpression) != nil }) { count = max(n,count) }
        }
        let mentioned = (try? NSRegularExpression(pattern: #"\b(?:это|это вот|этот|эту|this|that)\s+"# + subject + #"\b"#))?
            .numberOfMatches(in:text, range:NSRange(text.startIndex...,in:text)) ?? 0
        return max(count,mentioned)
    }

    static func asksForEntireSelection(_ text: String) -> Bool {
        let pattern = #"\b(?:(?:все|всё|всех)\s+(?:(?:мной|эти|те|что я|которые я)\s+)?(?:выдел|указ|показ|обв|отмеч|отмет|здани|объект)|(?:all|every)\s+(?:(?:of|the|these|those|my)\s+)*(?:select|marked|circled|pointed|objects|buildings))"#
        return text.lowercased().range(of:pattern,options:.regularExpression) != nil
    }

    static func canAnswerDestination(_ text: String) -> Bool {
        let answer = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return !answer.isEmpty && answer.count <= 200 && !answer.contains("?")
            && answer.range(of: #"\b(?:не (?:отправ\p{L}*|посылай)|do not send|don[’']t send|отмена|отмени|стоп|cancel|stop|forget|забудь|нарисуй|открой|покажи|объясни|расскажи|напиши|создай|draw|open|show|explain|write|create|instead)\b"#, options: .regularExpression) == nil
    }
}

struct ShareImage {
    let bytes: Data
    let fileExtension: String

    init(_ bytes: Data) throws {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.jpeg", "public.png"].contains(type),
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
            throw DesktopError.invalidAction("The selected object has no readable original image.")
        }
        self.bytes = bytes
        fileExtension = type == "public.png" ? "png" : "jpg"
    }
}

@MainActor
struct SelectedImageBatch {
    let images: [ShareImage]
    private let identifier = String(UUID().uuidString.prefix(6))

    func filename(_ index: Int) -> String { "Doppiko-\(identifier)-\(index + 1).\(images[index].fileExtension)" }

    init(items: [[String: Any]], source: DesktopSnapshot?, wholeScreen: Bool = false, original: (Int) -> Data?) throws {
        guard !items.isEmpty else { throw DesktopError.invalidAction("Choose the actual indicated images first.") }
        var seen = Set<String>(), usedMarks = Set<Int>()
        var crops: [CGRect] = []
        images = try items.map { item in
            if Set(item.keys) == ["object"], let n = Self.integer(item["object"]), n > 0,
               seen.insert("object \(n)").inserted, let bytes = original(n) {
                return try ShareImage(bytes)
            }
            if Set(item.keys) == ["x","y","width","height"], let source {
                let rect = try source.imageRect(item, minimumSize: 3)
                if !wholeScreen {
                    let marks = source.gestureRegions.isEmpty ? (source.gestureLoopBounds.map { [$0] } ?? []) : source.gestureRegions.map(\.bounds)
                    if !marks.isEmpty {
                        let full = CGRect(x:0,y:0,width:source.width,height:source.height)
                        let matches = marks.indices.filter { rect.contains(CGPoint(x:marks[$0].midX,y:marks[$0].midY)) }
                        let nearest = matches.min { a,b in
                            hypot(marks[a].midX-rect.midX,marks[a].midY-rect.midY) < hypot(marks[b].midX-rect.midX,marks[b].midY-rect.midY)
                        }
                        guard matches.count == 1, let nearest, usedMarks.insert(nearest).inserted,
                              rect != full || marks.contains(where: { $0.width * $0.height >= full.width * full.height * 0.9 }) else {
                            throw DesktopError.invalidAction("Crop the indicated subject on its source frame. If it was on an earlier screen use its saved object number.")
                        }
                    }
                }
                guard !crops.contains(where:{ PointerGestureSession.sameObject($0,rect) }) else { throw DesktopError.invalidAction("Repeated source rectangle.") }
                crops.append(rect)
                let bitmap = NSBitmapImageRep(cgImage: try source.croppedImage(rect))
                if let png = bitmap.representation(using: .png, properties: [:]) { return try ShareImage(png) }
            }
            throw DesktopError.invalidAction("Choose each object once, by its real memory number or a rectangle on the original source frame. No partial batch was prepared.")
        }
    }

    static func integer(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let integer = Int(exactly: n.doubleValue) else { return nil }
        return integer
    }

    /// Paste file URLs so apps receive independent attachments, including in a multi-selection.
    func copyFiles(to board: NSPasteboard, root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko-Selected-Images", isDirectory: true)) throws -> [URL] {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Clients can read file URLs lazily. Keep the active pasteboard batch alive.
        let held = Set((board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).map { $0.deletingLastPathComponent().standardizedFileURL })
        let old = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey, .isSymbolicLinkKey])) ?? []
        for entry in old where UUID(uuidString: entry.lastPathComponent) != nil && !held.contains(entry.standardizedFileURL) {
            if let attrs = try? entry.resourceValues(forKeys: [.creationDateKey, .isSymbolicLinkKey]), attrs.isSymbolicLink == false,
               let date = attrs.creationDate, date.timeIntervalSinceNow < -86_400 { try? fm.removeItem(at: entry) }
        }
        do {
            let urls = try images.enumerated().map { i, image in
                let file = dir.appendingPathComponent(filename(i))
                try image.bytes.write(to: file, options: .atomic)
                return file
            }
            try Task.checkCancellation()
            board.prepareForNewContents(with: .currentHostOnly)
            guard board.writeObjects(urls as [NSURL]), (board.pasteboardItems ?? []).compactMap({ $0.string(forType: .fileURL).flatMap(URL.init(string:)) }) == urls else {
                throw DesktopError.invalidAction("The clipboard did not accept the complete set of image files.")
            }
            return urls
        } catch { try? fm.removeItem(at: dir); throw error }
    }
}
