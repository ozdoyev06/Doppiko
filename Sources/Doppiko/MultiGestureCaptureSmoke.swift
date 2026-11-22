import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// Production gesture sampling/capture with a disposable Doppiko-owned scene.
/// Injected points never post mouse/keyboard events or move the user's pointer.
/// Images exist in memory only; the diagnostic contains counts and geometry.
@MainActor
enum MultiGestureCaptureSmoke {
    private final class FixtureView: NSView {
        override var isFlipped: Bool { true }
        override var isOpaque: Bool { true }
        var buildings: [CGRect] {
            let margin: CGFloat = 38
            let gap: CGFloat = 44
            let width = (bounds.width - margin * 2 - gap * 2) / 3
            return (0..<3).map { CGRect(x:margin + CGFloat($0)*(width+gap),y:38,width:width,height:bounds.height-76) }
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(srgbRed: 0.055, green: 0.055, blue: 0.055, alpha: 1).setFill()
            bounds.fill()
            let colors = [NSColor(srgbRed: 0.90, green: 0.20, blue: 0.12, alpha: 1),
                          NSColor(srgbRed: 0.08, green: 0.45, blue: 0.90, alpha: 1),
                          NSColor(srgbRed: 0.10, green: 0.80, blue: 0.23, alpha: 1)]
            for (index, rect) in buildings.enumerated() {
                colors[index].setFill()
                NSBezierPath(roundedRect: rect, xRadius: 20, yRadius: 20).fill()
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                let title = ["Building A","Building B","Building C"][index]
                (title as NSString).draw(in: CGRect(x: rect.minX + 10, y: rect.midY - 20,
                    width: rect.width - 20, height: 48), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 34, weight: .medium),
                        .foregroundColor: NSColor.white, .paragraphStyle: paragraph
                    ])
            }
        }
    }

    static func run() async -> Int32 {
        var fields: [String: Any] = ["passed": false, "networkUsed": false, "pixelsSaved": false,
            "hardwareEventsPosted": false, "fixtureOnly": true]
        guard DesktopPermissions.screenGranted, !DesktopPermissions.screenLocked else {
            fields["stage"] = "screen_permission_or_session"
            return report(fields)
        }
        let instanceGuard: GUIInstanceGuard
        do {
            guard let acquired = try GUIInstanceGuard.acquire() else {
                fields["stage"] = "ordinary_gui_already_running"
                fields["inconclusive"] = true
                return report(fields)
            }
            instanceGuard = acquired
        } catch {
            fields["stage"] = "instance_guard_unavailable"
            fields["inconclusive"] = true
            return report(fields)
        }
        defer { withExtendedLifetime(instanceGuard) {} }
        NSApp.setActivationPolicy(.accessory)
        let previous = NSWorkspace.shared.frontmostApplication
        let display = CGMainDisplayID()
        let displayBounds = CGDisplayBounds(display)
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
        } ?? NSScreen.main
        guard let screen else { fields["stage"] = "display"; return report(fields) }
        // Respect visibleFrame so the macOS bar/recording indicators stay clear.
        let available = screen.visibleFrame.insetBy(dx: 32, dy: 30)
        let frame = CGRect(x: available.minX, y: available.minY,
                           width: available.width, height: max(260, available.height - 24))
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Doppiko · Three-object gesture check"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let fixture = FixtureView(frame: CGRect(origin: .zero, size: frame.size))
        window.contentView = fixture
        window.setFrameTopLeftPoint(CGPoint(x: available.minX, y: available.maxY))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        func global(_ local: CGPoint) -> CGPoint {
            let base = fixture.convert(local, to: nil)
            let appKit = window.convertPoint(toScreen: base)
            return CGPoint(x: appKit.x, y: displayBounds.height - appKit.y)
        }
        let localCenters = fixture.buildings.map { CGPoint(x: $0.midX, y: $0.midY) }
        let centers = localCenters.map(global)
        let radius = min(fixture.buildings[0].width, fixture.buildings[0].height) * 0.28
        func point(object: Int, index: Int) -> CGPoint {
            let angle = -.pi / 2 + Double(index) / 40 * .pi * 2
            let center = localCenters[object]
            return global(CGPoint(x: center.x + cos(angle) * radius,
                                  y: center.y + sin(angle) * radius))
        }
        var fixturePoint = point(object: 0, index: 0)
        let desktop = DesktopController(pointerProvider: { fixturePoint })
        let points = PointingMemory(root:nil), thread = UUID()
        desktop.onPointed = { item in points.append(item,thread:thread) }
        desktop.failSafeEnabled = false
        desktop.reducedMotion = true
        defer {
            desktop.stop()
            let restorePrevious = NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            window.orderOut(nil)
            window.close()
            if restorePrevious, let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                _ = previous.activate(options: [])
            }
        }
        var stage = "fixture_present"
        do {
            let focusDeadline = ProcessInfo.processInfo.systemUptime + 1.2
            while ProcessInfo.processInfo.systemUptime < focusDeadline {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
                   window.isKeyWindow { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
                  window.isKeyWindow else {
                fields["stage"] = "fixture_not_frontmost"
                fields["inconclusive"] = true
                return report(fields)
            }
            fixture.displayIfNeeded()
            try await Task.sleep(nanoseconds: 100_000_000)
            desktop.beginPointing()
            stage = "three_circles"
            for object in centers.indices {
                for index in 0...40 {
                    try Task.checkCancellation()
                    fixturePoint = point(object: object, index: index)
                    // Exceeds the production 40ms acceptance floor; the real
                    // timer—not a direct internal sample call—records input.
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            desktop.endPointing()
            stage = "production_capture"
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
                  window.isKeyWindow else {
                fields["stage"] = "fixture_lost_foreground"
                fields["inconclusive"] = true
                return report(fields)
            }
            let snapshot = try desktop.capture(includePointing: true)
            fields["capturePerformed"] = true
            fields["regionCount"] = snapshot.gestureRegions.count
            fields["focusImageCount"] = snapshot.allFocusImages.count
            fields["sampleCount"] = snapshot.trail.count
            func imagePoint(_ global: CGPoint) -> CGPoint {
                CGPoint(x: (global.x - snapshot.displayBounds.minX) / snapshot.displayBounds.width * CGFloat(snapshot.width),
                        y: (global.y - snapshot.displayBounds.minY) / snapshot.displayBounds.height * CGFloat(snapshot.height))
            }
            let expected = centers.map(imagePoint)
            let ordered = snapshot.gestureRegions.count == centers.count && centers.indices.allSatisfy { index in
                let rect = snapshot.gestureRegions[index].bounds
                return hypot(rect.midX - expected[index].x, rect.midY - expected[index].y)
                    < max(12, radius * 0.30 * CGFloat(snapshot.width) / snapshot.displayBounds.width)
            }
            fields["orderedCentersMatch"] = ordered
            fields["regionBounds"] = snapshot.gestureRegions.map {
                ["x": $0.bounds.minX, "y": $0.bounds.minY, "width": $0.bounds.width, "height": $0.bounds.height]
            }
            let prompt = snapshot.gestureDescription
            let allNamed = centers.indices.allSatisfy { prompt.contains("Object " + String($0+1) + ":") }
            fields["promptIncludesAllObjects"] = allNamed
            stage = "actual_crop_pixels"
            let crops = Array(snapshot.allFocusImages.prefix(2))
            let colors = try crops.map { try colorCounts($0.data) }
            let distinct = colors.count == 2 && colors[0].redFraction > 0.15 && colors[1].blueFraction > 0.15
                && colors[0].red > colors[0].blue * 3 && colors[1].blue > colors[1].red * 3
            fields["cropColorCounts"] = colors.map { ["red": $0.red, "blue": $0.blue, "pixels": $0.total] }
            fields["actualDistinctPanelColors"] = distinct
            fields["cropObjectIndices"] = crops.map(\.objectIndices)
            guard points.count(thread) == centers.count else { throw DesktopError.captureFailed }
            let ids = centers.indices.map { $0+1 }
            points.setSelection(ids,thread:thread)
            let local = SelectedImageDelivery(plan:{ _,_,_ in throw DesktopError.captureFailed },language:.english)
            let draft = try await local.prepare(request:"send them",thread:thread,source:nil,points:points,first:ids.count+1,pending:nil)
            let originals = try draft.batch.images.map { try colorCounts($0.bytes) }
            let verified = originals.count == 3 && originals[0].redFraction > 0.55 && originals[1].blueFraction > 0.55 && originals[2].green > originals[2].total/2
            fields["independentSavedOriginals"] = draft.batch.images.count
            fields["threeOriginalColorsVerified"] = verified
            stage = "manual_selection"
            let manual = try manualSelection(frame:snapshot,screen:screen,centers:expected)
            fields["manualFramesVerified"] = manual
            fields["passed"] = manual && ordered && allNamed && verified && crops.count == 2 && distinct
                && crops[0].objectIndices == [1] && crops[1].objectIndices == [2]
            fields["stage"] = "completed"
        } catch {
            fields["stage"] = stage
            fields["errorCode"] = (error as NSError).code
            fields["errorDomain"] = (error as NSError).domain
        }
        return report(fields)
    }

    /// Exercise the actual AppKit picker. Events are delivered only to our own test view.
    private static func manualSelection(frame: DesktopSnapshot, screen: NSScreen, centers: [CGPoint]) throws -> Bool {
        var result: Result<[PointingObservation],Error>?
        let picker = ScreenRegionPicker(language:.english) { result = $0 }
        try picker.present(screens:[(screen,frame)])
        defer { if result == nil { picker.cancel() } }
        guard let window = NSApp.windows.first(where:{ $0.identifier?.rawValue == "DoppikoRegionPicker" && $0.isVisible }),
              let view = window.contentView else { return false }
        for center in centers {
            let scale = CGSize(width:view.bounds.width/CGFloat(frame.width),height:view.bounds.height/CGFloat(frame.height))
            for (type,offset) in [(NSEvent.EventType.leftMouseDown,CGFloat(-32)),(.leftMouseDragged,32),(.leftMouseUp,32)] {
                let point = view.convert(CGPoint(x:(center.x+offset)*scale.width,y:(center.y+offset)*scale.height),to:nil)
                guard let event = NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1) else { return false }
                switch type {
                case .leftMouseDown: view.mouseDown(with:event)
                case .leftMouseDragged: view.mouseDragged(with:event)
                default: view.mouseUp(with:event)
                }
            }
        }
        guard let enter = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,characters:"\r",charactersIgnoringModifiers:"\r",isARepeat:false,keyCode:36) else { return false }
        view.keyDown(with:enter)
        let objects = try result?.get() ?? []
        let colors = try objects.compactMap(\.jpeg).map(colorCounts)
        return colors.count == 3 && colors[0].redFraction > 0.45 && colors[1].blueFraction > 0.45 && colors[2].green > colors[2].total/2
    }

    private struct ColorCounts {
        let red: Int
        let blue: Int
        let green: Int
        let total: Int
        var redFraction: Double { Double(red) / Double(max(1, total)) }
        var blueFraction: Double { Double(blue) / Double(max(1, total)) }
    }
    private static func colorCounts(_ data: Data) throws -> ColorCounts {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw NSError(domain: "Doppiko.MultiGestureCheck", code: 1)
        }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { throw NSError(domain: "Doppiko.MultiGestureCheck", code: 2) }
        var red = 0, blue = 0, green = 0, total = 0
        for offset in stride(from: 0, to: pixels.count, by: 4 * 3) {
            let r = Int(pixels[offset]), g = Int(pixels[offset + 1]), b = Int(pixels[offset + 2])
            if r > 110, r * 10 > g * 15, r * 10 > b * 18 { red += 1 }
            if b > 110, b * 10 > r * 15, b * 10 > g * 13 { blue += 1 }
            if g > 110, g * 10 > r * 15, g * 10 > b * 15 { green += 1 }
            total += 1
        }
        return .init(red:red,blue:blue,green:green,total:total)
    }

    private static func report(_ original: [String: Any]) -> Int32 {
        var fields = original
        do {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Doppiko/Diagnostics", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            let file = base.appendingPathComponent("multi-gesture-check.json")
            try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])
                .write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { fields["diagnosticWriteFailed"] = true }
        if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) { print("MULTI_GESTURE_CHECK " + text) }
        if fields["passed"] as? Bool == true { return 0 }
        return fields["inconclusive"] as? Bool == true ? 2 : 1
    }
}
