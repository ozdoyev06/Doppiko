import AppKit
import Vision

/// Evidence is read from the pixels of the messaging app, independently of the model's captions.
struct ShareScreenEvidence {
    let frame: DesktopSnapshot
    let pid: pid_t

    func region(_ fields: [String: Any]) throws -> CGRect {
        let box = try frame.imageRect(fields, minimumSize: 3)
        if let windows = frame.guideWindows {
            for fraction in [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.9, y: 0.9)] {
                let point = try frame.globalPoint(x: box.minX + box.width * fraction.x, y: box.minY + box.height * fraction.y)
                guard windows.first(where: { $0.layer == 0 && $0.bounds.contains(point) })?.pid == pid else {
                    throw DesktopError.invalidAction("The target region is outside the visible messenger window.")
                }
            }
        }
        return box
    }

    /// Vision can load its recognition model on first use. Keep that work off the UI thread.
    static func lines(in image: CGImage) async throws -> [String] {
        try await textLocations(in:image).map(\.text)
    }

    private static func textLocations(in image: CGImage) async throws -> [(text:String, box:CGRect)] {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            let supported = (try? request.supportedRecognitionLanguages()) ?? []
            var languages: [String] = []
            for language in Locale.preferredLanguages + ["en-US","ru-RU"] {
                if let match = supported.first(where: { $0.prefix(2) == language.prefix(2) }), !languages.contains(match) { languages.append(match) }
            }
            if !languages.isEmpty { request.recognitionLanguages = languages }
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { observation in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                let b = observation.boundingBox
                return (text, CGRect(x:b.minX * CGFloat(image.width),y:(1-b.maxY) * CGFloat(image.height),
                                     width:b.width * CGFloat(image.width),height:b.height * CGFloat(image.height)))
            }
        }.value
    }

    /// Only locate an empty search field in the upper left of the active messenger.
    /// Navigation still rechecks the live pixels before entering a name.
    func contactSearchField() async throws -> [String:Any]? {
        let bounds: CGRect
        if let windows = frame.guideWindows {
            guard let window = windows.first(where:{ $0.pid == pid && $0.layer == 0 }) else { return nil }
            bounds = window.bounds
        } else { bounds = frame.displayBounds }
        let display = frame.displayBounds
        let sx = CGFloat(frame.width)/display.width, sy = CGFloat(frame.height)/display.height
        let area = CGRect(x:(bounds.minX-display.minX)*sx,y:(bounds.minY-display.minY)*sy,
                          width:min(420,bounds.width*0.65)*sx,height:min(160,bounds.height*0.35)*sy)
            .integral.intersection(CGRect(x:0,y:0,width:frame.width,height:frame.height))
        guard !area.isEmpty else { return nil }
        let labels = ["search","поиск","искать","найти","suchen","buscar","rechercher","cerca","пошук","іздеу"]
        let matches = try await Self.textLocations(in:frame.croppedImage(area)).filter { labels.contains(Self.normalized($0.text)) }
        guard matches.count == 1, let match = matches.first else { return nil }
        let box = match.box.offsetBy(dx:area.minX,dy:area.minY).insetBy(dx:-4,dy:-4).intersection(area).integral
        let fields: [String:Any] = ["x":box.minX,"y":box.minY,"width":box.width,"height":box.height]
        return (try? region(fields)) == nil ? nil : fields
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive,.diacriticInsensitive,.widthInsensitive], locale: .current)
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Acknowledge a storage warning only when its body and literal OK control
    /// are visible together. Other dialogs can use OK for destructive actions.
    func storageNotice(button: CGRect, body: CGRect) async throws -> Bool {
        guard button.minY >= body.maxY - 4, abs(body.midX-button.midX) < max(button.width,body.width)*0.5,
              button.minY-body.maxY < max(button.height*6,body.height) else { return false }
        let labels = try await Self.lines(in:frame.croppedImage(button)).map(Self.normalized)
        guard labels == ["ok"] || labels == ["ок"] else { return false }
        let message = try await Self.lines(in:frame.croppedImage(body)).map(Self.normalized).joined(separator:" ")
        return ["мало свободного места","свободное место:","low disk space","low on disk space","free disk space","running out of disk space"].contains(where:message.contains)
    }

    func matchesName(_ name: String, in box: CGRect, header: Bool = false) async throws -> Bool {
        if header, let p = try? frame.globalPoint(x:box.midX,y:box.midY), let window = frame.guideWindows?.first(where: { $0.layer == 0 && $0.pid == pid && $0.bounds.contains(p) }) {
            guard p.y <= window.bounds.minY + window.bounds.height * 0.30,
                  window.bounds.width < 650 || p.x > window.bounds.minX + window.bounds.width * 0.18 else { return false }
        }
        let accepted = Self.normalized(name)
        let crop = try frame.croppedImage(box)
        if try await Self.lines(in:crop).contains(where:{ Self.normalized($0) == accepted }) { return true }
        guard header, let enhanced = await ShareRecipientEvidence.legibleHeader(crop) else { return false }
        return try await Self.lines(in:enhanced).contains { Self.normalized($0) == accepted }
    }

    func containsDuplicateName(_ name: String, at row: CGRect) async throws -> Bool {
        let strip = CGRect(x:max(0,row.minX-4),y:0,width:min(row.width+8,CGFloat(frame.width)-max(0,row.minX-4)),height:CGFloat(frame.height))
        let matches = try await Self.lines(in:frame.croppedImage(strip)).filter { Self.normalized($0) == Self.normalized(name) }
        return matches.count > 1
    }

    func emptyComposer(_ fields: [String:Any], below header: CGRect) async throws -> CGRect {
        let box = try region(fields)
        let labels = try await Self.lines(in: frame.croppedImage(box)).map(Self.normalized)
        let placeholders = ["message","imessage","type a message","write a message","send a message","сообщение","введите сообщение","написать сообщение","напишите сообщение","написать","mensaje","nachricht","écrire un message","scrivi un messaggio","повідомлення","хабарлама"]
        let center = try frame.globalPoint(x:box.midX,y:box.midY)
        let window = frame.guideWindows?.first { $0.layer == 0 && $0.pid == pid && $0.bounds.contains(center) }?.bounds ?? frame.displayBounds
        let headerPoint = try frame.globalPoint(x:header.midX,y:header.midY)
        let samePane = window.width < 650 || (center.x > window.minX + window.width * 0.18 && window.contains(headerPoint))
        guard center.y > window.minY + window.height * 0.60, box.midY > header.maxY,
              samePane, labels.contains(where: { line in
            let trimmed = line.trimmingCharacters(in:.punctuationCharacters.union(.whitespaces))
            return placeholders.contains(where:{ Self.normalized($0) == trimmed })
        }) else { throw DesktopError.invalidAction("No empty conversation composer was verified. Preserve any existing draft.") }
        return box
    }

    func isSendControl(_ box: CGRect) async throws -> Bool {
        let names = ["send","отправить","отослать","senden","enviar","envoyer","invia","надіслати","жіберу"]
        func isSend(_ label: String) -> Bool {
            let words = Self.normalized(label).components(separatedBy:CharacterSet.letters.inverted)
            return words.first(where: { !$0.isEmpty }).map(names.contains) == true
        }
        if try await Self.lines(in:frame.croppedImage(box)).contains(where:isSend) { return true }
        guard frame.guideWindows != nil else { return false }
        let point = try frame.globalPoint(x:box.midX,y:box.midY)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system,0.10)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system,Float(point.x),Float(point.y),&found) == .success, let control = found else { return false }
        var owner: pid_t = 0
        guard AXUIElementGetPid(control,&owner) == .success, owner == pid else { return false }
        return [kAXTitleAttribute,kAXDescriptionAttribute,kAXHelpAttribute].contains { attribute in
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(control,attribute as CFString,&value) == .success && (value as? String).map(isSend) == true
        }
    }

    func changed(_ box: CGRect, from previous: DesktopSnapshot) throws -> Bool {
        guard frame.width == previous.width, frame.height == previous.height, frame.displayID == previous.displayID else {
            throw DesktopError.invalidAction("The screen geometry changed. Delivery cannot be verified against the previous frame.")
        }
        return try GuidePatch(frame.croppedImage(box)).differs(from: GuidePatch(previous.croppedImage(box)))
    }

    @MainActor func attachments(_ fields: Any?, batch: SelectedImageBatch) async throws -> [CGRect] {
        guard let fields = fields as? [[String: Any]], fields.count == batch.images.count else {
            throw DesktopError.invalidAction("Locate one distinct thumbnail or exact filename for every prepared image.")
        }
        let originals = try batch.images.map { image -> (CGImage,GuidePatch) in
            guard let src = CGImageSourceCreateWithData(image.bytes as CFData,nil),
                  let original = CGImageSourceCreateImageAtIndex(src,0,nil) else { throw DesktopError.captureFailed }
            return (original,try GuidePatch(original))
        }
        var boxes: [CGRect] = [], candidates: [[Int]] = []
        for field in fields {
            try Task.checkCancellation()
            let box = try region(field)
            guard !boxes.contains(where: { $0.intersection(box).width * $0.intersection(box).height > min($0.width * $0.height, box.width * box.height) * 0.5 }) else {
                throw DesktopError.invalidAction("Two attachments refer to the same visible item.")
            }
            let displayed = try frame.croppedImage(box), target = try GuidePatch(displayed)
            var matches: [Int] = []
            for (i, (original,patch)) in originals.enumerated() {
                if !target.differs(from:patch) { matches.append(i); continue }
                // Clients can crop tile edges to fit a different aspect ratio.
                let scale = min(CGFloat(original.width)/CGFloat(displayed.width),CGFloat(original.height)/CGFloat(displayed.height))
                let w = CGFloat(displayed.width)*scale, h = CGFloat(displayed.height)*scale
                if (CGFloat(original.width)-w > 1 || CGFloat(original.height)-h > 1),
                   let center = original.cropping(to:CGRect(x:(CGFloat(original.width)-w)/2,y:(CGFloat(original.height)-h)/2,width:w,height:h)),
                   try !target.differs(from:GuidePatch(center)) { matches.append(i) }
            }
            // A model frequently includes the album gutter or selection border in its box.
            // Trim a bounded margin and compare the whole remaining tile to the original.
            if matches.isEmpty {
                for margin in [2, 4, 8, 12] where CGFloat(margin) <= min(box.width,box.height) * 0.1 {
                    let inner = box.insetBy(dx:CGFloat(margin),dy:CGFloat(margin))
                    let tile = try GuidePatch(frame.croppedImage(inner))
                    for (i,(original,patch)) in originals.enumerated() {
                        let scale = min(CGFloat(original.width)/inner.width, CGFloat(original.height)/inner.height)
                        let w = inner.width*scale, h = inner.height*scale
                        if !tile.differs(from:patch) { matches.append(i) }
                        else if let crop = original.cropping(to:CGRect(x:(CGFloat(original.width)-w)/2,y:(CGFloat(original.height)-h)/2,width:w,height:h)),
                                try !tile.differs(from:GuidePatch(crop)) { matches.append(i) }
                    }
                    if !matches.isEmpty { break }
                }
            }
            if matches.isEmpty {
                let labels = Set(try await Self.lines(in:displayed).map(Self.normalized))
                matches = batch.images.indices.filter { labels.contains(Self.normalized(batch.filename($0))) }
            }
            guard !matches.isEmpty else { throw DesktopError.invalidAction("A thumbnail does not match any prepared original or staged filename.") }
            candidates.append(matches)
            boxes.append(box)
        }
        // Gallery layouts may reorder tiles. Each original must still have its own visible tile.
        var owner = [Int](repeating:-1,count:originals.count)
        func assign(_ tile: Int, seen: inout Set<Int>) -> Bool {
            for original in candidates[tile] where seen.insert(original).inserted {
                let previous = owner[original]
                if previous < 0 || assign(previous,seen:&seen) { owner[original] = tile; return true }
            }
            return false
        }
        for tile in candidates.indices {
            var seen = Set<Int>()
            guard assign(tile,seen:&seen) else { throw DesktopError.invalidAction("The gallery contains a duplicate or a missing original.") }
        }
        return boxes
    }
}
