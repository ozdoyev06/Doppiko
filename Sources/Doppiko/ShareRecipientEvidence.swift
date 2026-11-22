import AppKit
import ApplicationServices

/// A visible chat header verified before paste can remain exposed to Accessibility
/// underneath an attachment sheet. Revalidate its identity and ancestry on every use.
@MainActor
struct ShareRecipientEvidence {
    let name: String
    let header: CGRect
    let original: DesktopSnapshot
    let owner: GuideWindow?
    private var window: AXUIElement?
    private var heading: AXUIElement?

    init(name: String, header: CGRect, original: DesktopSnapshot, pid: pid_t) {
        self.name = name
        self.header = header
        self.original = original
        let point = try? original.globalPoint(x:header.midX,y:header.midY)
        owner = point.flatMap { p in original.guideWindows?.first { $0.layer == 0 && $0.bounds.contains(p) } }
        guard let owner, owner.pid == pid, let point else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.15)
        guard let window = Self.element(app,kAXFocusedWindowAttribute),
              let bounds = Self.bounds(window), Self.sameBounds(bounds,owner.bounds) else { return }
        self.window = window
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(app,Float(point.x),Float(point.y),&hit) == .success,
           let hit, Self.named(hit,name), Self.belongs(hit,to:window) { heading = hit }
    }

    func matches(_ current: ShareScreenEvidence) async throws -> Bool {
        guard current.frame.displayID == original.displayID else { return false }
        var box = header
        if let owner {
            guard owner.pid == current.pid, let windows = current.frame.guideWindows,
                  let parent = windows.first(where: { $0.id == owner.id && $0.pid == current.pid }),
                  let front = windows.first(where:{ $0.pid == current.pid && $0.layer == 0 }) else { return false }
            let delta = CGPoint(x:parent.bounds.minX-owner.bounds.minX,y:parent.bounds.minY-owner.bounds.minY)
            guard current.frame.displayBounds == original.displayBounds, current.frame.width == original.width, current.frame.height == original.height else { return false }
            box = header.offsetBy(dx:delta.x * CGFloat(original.width)/original.displayBounds.width,dy:delta.y * CGFloat(original.height)/original.displayBounds.height)
            let app = AXUIElementCreateApplication(current.pid)
            AXUIElementSetMessagingTimeout(app,0.15)
            let focused = Self.element(app,kAXFocusedWindowAttribute)
            let children = window.flatMap { Self.attribute($0,kAXChildrenAttribute) as? [AXUIElement] } ?? []
            let sheets = children.filter { Self.attribute($0,kAXRoleAttribute) as? String == kAXSheetRole }
            let attached = sheets.contains { sheet in
                guard let bounds = Self.bounds(sheet), Self.sameBounds(bounds,front.bounds), let focused, let window else { return false }
                return CFEqual(focused,sheet) || CFEqual(focused,window)
            }
            guard front.id == parent.id || attached else { return false }
            if let heading, let window, let focused, (CFEqual(focused,window) || attached),
               Self.named(heading,name), Self.belongs(heading,to:window),
               let bounds = Self.bounds(heading), let point = try? current.frame.globalPoint(x:box.midX,y:box.midY),
               bounds.insetBy(dx:-4,dy:-4).contains(point) { return true }
            if attached {
                let global = CGRect(x:parent.bounds.minX + header.minX * original.displayBounds.width / CGFloat(original.width) + original.displayBounds.minX - owner.bounds.minX,
                                    y:parent.bounds.minY + header.minY * original.displayBounds.height / CGFloat(original.height) + original.displayBounds.minY - owner.bounds.minY,
                                    width:header.width*original.displayBounds.width/CGFloat(original.width),height:header.height*original.displayBounds.height/CGFloat(original.height))
                if let image = GuideWindow.image(in:global,windows:[parent],bestResolution:true) {
                    return try await ShareScreenEvidence.lines(in:image).contains { ShareScreenEvidence.normalized($0) == ShareScreenEvidence.normalized(name) }
                }
            }
        }
        guard let fields = try? current.region(["x":box.minX,"y":box.minY,"width":box.width,"height":box.height]) else { return false }
        if try await current.matchesName(name,in:fields,header:true) { return true }
        // Telegram dims the parent chat while presenting its media preview. Restore
        // text contrast locally and still require the exact OCR name.
        guard let enhanced = Self.legibleHeader(try current.frame.croppedImage(fields)) else { return false }
        return try await ShareScreenEvidence.lines(in:enhanced).contains { ShareScreenEvidence.normalized($0) == ShareScreenEvidence.normalized(name) }
    }

    private static func legibleHeader(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        guard w > 1, h > 1, w <= 4096, h <= 512,
              let context = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return nil }
        context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        let pixels = data.assumingMemoryBound(to:UInt8.self)
        var histogram = [Int](repeating:0,count:256)
        for i in 0..<w*h { histogram[Int(pixels[i])] += 1 }
        func percentile(_ rank: Int) -> Int {
            var n = 0
            for i in histogram.indices { n += histogram[i]; if n > rank { return i } }
            return 255
        }
        let lo = percentile(w*h/200), hi = percentile(w*h - 1 - w*h/200)
        guard hi-lo >= 6, hi-lo < 200 else { return nil }
        for i in 0..<w*h { pixels[i] = UInt8(clamping:(Int(pixels[i])-lo)*255/(hi-lo)) }
        return context.makeImage()
    }

    private static func attribute(_ element: AXUIElement,_ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element,key as CFString,&value) == .success ? value : nil
    }
    private static func element(_ item: AXUIElement,_ key: String) -> AXUIElement? {
        guard let value = attribute(item,key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    private static func named(_ item: AXUIElement,_ name: String) -> Bool {
        [kAXTitleAttribute,kAXValueAttribute,kAXDescriptionAttribute].contains { key in
            (attribute(item,key) as? String).map(ShareScreenEvidence.normalized) == ShareScreenEvidence.normalized(name)
        }
    }
    private static func belongs(_ item: AXUIElement,to window: AXUIElement) -> Bool {
        element(item,kAXWindowAttribute).map { CFEqual($0,window) } == true
    }
    private static func sameBounds(_ a: CGRect,_ b: CGRect) -> Bool {
        abs(a.minX-b.minX)<4 && abs(a.minY-b.minY)<4 && abs(a.width-b.width)<4 && abs(a.height-b.height)<4
    }
    private static func bounds(_ item: AXUIElement) -> CGRect? {
        guard let p = attribute(item,kAXPositionAttribute), let s = attribute(item,kAXSizeAttribute),
              CFGetTypeID(p)==AXValueGetTypeID(), CFGetTypeID(s)==AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue,.cgPoint,&origin), AXValueGetValue(s as! AXValue,.cgSize,&size) else { return nil }
        return CGRect(origin:origin,size:size)
    }
}
