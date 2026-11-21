import AppKit
import CoreGraphics
import ImageIO
import QuartzCore

/// Pixel verification of the actual window compositor. The opaque fixtures
/// cover user applications, and images live only in memory: no API, saved
/// screenshot, microphone, input event or hardware-pointer movement is used.
@MainActor
enum GestureTrailCaptureSmoke {
    static func run() async -> Int32 {
        let started = ProcessInfo.processInfo.systemUptime
        guard CGPreflightScreenCaptureAccess() else { return report(false, reason: "screen_permission") }
        guard !DesktopPermissions.screenLocked else { return report(false, reason: "screen_locked") }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return report(false, reason: "no_display") }
        let displayID = CGMainDisplayID(), bounds = CGDisplayBounds(CGMainDisplayID())
        guard bounds.width > 40, bounds.height > 40, CGDisplayIsAsleep(displayID) == 0 else {
            return report(false, reason: "display_unavailable")
        }
        let front = NSWorkspace.shared.frontmostApplication
        let windows = screens.map { screen -> NSPanel in
            let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            window.isOpaque = true
            window.backgroundColor = NSColor(calibratedWhite: 0.045, alpha: 1)
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.isReleasedWhenClosed = false
            window.animationBehavior = .none
            // Above the menu bar and ordinary apps, below the gesture layer.
            window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.contentView = TrailCaptureFixtureView(frame: CGRect(origin: .zero, size: screen.frame.size))
            return window
        }
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: bounds.minX + bounds.width * x, y: bounds.minY + bounds.height * y)
        }
        var pointer = point(0.30, 0.23)
        let desktop = DesktopController(pointerProvider: { pointer })
        defer {
            desktop.stop()
            windows.forEach { $0.orderOut(nil); $0.close() }
            if let front, !front.isTerminated { front.activate(options: []) }
        }
        do {
            windows.forEach { $0.orderFrontRegardless() }
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 120_000_000)
            desktop.beginPointing()
            for position in [point(0.36, 0.24), point(0.41, 0.29), point(0.48, 0.32), point(0.55, 0.37)] {
                pointer = position
                try await Task.sleep(nanoseconds: 65_000_000)
            }
            desktop.endPointing()
            try await Task.sleep(nanoseconds: 100_000_000)
            guard let visible = CGDisplayCreateImage(displayID) else { throw SmokeError.capture }
            let endpoint = try brightness(visible, at: pointer, displayBounds: bounds)
            let mirror = CGPoint(x: pointer.x, y: bounds.minY + bounds.height * 0.63)
            let mirrored = try brightness(visible, at: mirror, displayBounds: bounds)
            let alignedWithPointer = endpoint > 0.50 && mirrored < 0.25
            let fadingAfterRelease = desktop.hasLiveGesture

            // This is exactly the production screenshot path, after release
            // while the visible user trail is still finishing its fade.
            let snapshot = try desktop.capture(includePointing: true)
            guard let source = CGImageSourceCreateWithData(snapshot.jpegData as CFData, nil),
                  let clean = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw SmokeError.decode }
            let cleanBrightness = try brightness(clean, at: pointer, displayBounds: snapshot.displayBounds)
            let excludedFromModelImage = cleanBrightness < 0.30
            let capturePreservedFade = desktop.hasLiveGesture
            let expectedCursor = CGPoint(x: (pointer.x - snapshot.displayBounds.minX) / snapshot.displayBounds.width * CGFloat(snapshot.width),
                                         y: (pointer.y - snapshot.displayBounds.minY) / snapshot.displayBounds.height * CGFloat(snapshot.height))
            let cursorGeometryMatches = hypot(snapshot.cursor.x - expectedCursor.x, snapshot.cursor.y - expectedCursor.y) < 0.01

            try await Task.sleep(nanoseconds: 100_000_000)
            guard let resumed = CGDisplayCreateImage(displayID) else { throw SmokeError.capture }
            let visibleAgain = try brightness(resumed, at: pointer, displayBounds: bounds) > 0.50
            desktop.stop()
            let stoppedImmediately = !desktop.hasLiveGesture
            try await Task.sleep(nanoseconds: 80_000_000)
            guard let cleared = CGDisplayCreateImage(displayID) else { throw SmokeError.capture }
            let pixelsCleared = try brightness(cleared, at: pointer, displayBounds: bounds) < 0.25
            let memory = PointingMemory(root: nil), thread = UUID()
            desktop.onPointed = { item in memory.append(item, thread: thread) }
            desktop.beginPointing()
            for target in [point(0.25, 0.45), point(0.50, 0.45), point(0.75, 0.45)] {
                pointer = target
                try await Task.sleep(for: .milliseconds(690))
            }
            desktop.endPointing()
            let remembered = memory.count(thread)
            let archived = memory.page(thread: thread, from: 1)
            let keptHoverImages = remembered == 3 && archived?.sheet != nil && archived?.summary.contains("#3 hover") == true
            let passed = keptHoverImages && alignedWithPointer && fadingAfterRelease && excludedFromModelImage && capturePreservedFade
                && cursorGeometryMatches && visibleAgain && stoppedImmediately && pixelsCleared
            return report(passed, reason: passed ? "compositor_and_clean_capture_verified" : "pixel_verification_failed",
                          fields: ["rememberedObjects": remembered, "keptHoverImages": keptHoverImages, "alignedWithPointer": alignedWithPointer, "endpointVisible": endpoint > 0.50,
                                   "mirrorClear": mirrored < 0.25,
                                   "fadingAfterRelease": fadingAfterRelease, "excludedFromModelImage": excludedFromModelImage,
                                   "capturePreservedFade": capturePreservedFade, "cursorGeometryMatches": cursorGeometryMatches,
                                   "visibleAgain": visibleAgain, "stoppedImmediately": stoppedImmediately,
                                   "pixelsCleared": pixelsCleared, "apiUsed": false, "mouseEventsPosted": false,
                                   "seconds": ProcessInfo.processInfo.systemUptime - started])
        } catch is CancellationError { return report(false, reason: "cancelled") }
        catch { return report(false, reason: "capture_or_pixel_read_failed") }
    }

    /// Opt-in live regression: every pixel is drawn in memory. The nonce never appears in text sent to the model.
    static func verifyArchivedVision() async -> Int32 {
        guard KeychainStore.containsKey() else { return report(false, reason: "missing_key") }
        let ledger = BudgetLedger.shared, before = ledger.estimatedSpent
        let previous = ledger.taskLimit, enabled = ledger.taskLimitEnabled
        ledger.taskLimit = min(previous, 0.025); ledger.taskLimitEnabled = true
        defer { ledger.taskLimit = previous; ledger.taskLimitEnabled = enabled }
        ledger.beginTask()
        let memory = PointingMemory(root: nil), thread = UUID()
        var answer = ""
        for index in 1...12 {
            let code = String(Int.random(in: 100_000...999_999))
            if index == 10 { answer = code }
            let tile = NSImage(size: CGSize(width: 230, height: 110), flipped: false) { rect in
                NSColor.white.setFill(); NSBezierPath(rect: rect).fill()
                (code as NSString).draw(at: CGPoint(x: 18, y: 26),
                    withAttributes: [.foregroundColor: NSColor.black, .font: NSFont.monospacedDigitSystemFont(ofSize: 43, weight: .medium)])
                return true
            }
            let jpeg = tile.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .jpeg, properties: [:])
            guard let jpeg else { return report(false, reason: "synthetic_tile_failed") }
            memory.append(.init(kind: .hover, time: Date(), displayID: 1, area: .zero, label: "", jpeg: jpeg), thread: thread)
        }
        guard let page = memory.page(thread: thread, from: 7) else { return report(false, reason: "missing_page") }
        do {
            let response = try await OpenAIClient().respond(input: [page.message,
                ["role": "user", "content": "Read the six digits in tile #10 of my earlier pointing memory. Reply with only those six digits."]],
                reasoningEffort: "low", maxOutputTokens: 512, responseTimeout: 30)
            let correct = response.text.trimmingCharacters(in: .whitespacesAndNewlines) == answer
            return report(correct, reason: correct ? "archived_visual_object_verified" : "wrong_object_or_code",
                          fields: ["rememberedObjects": memory.count(thread), "requestedObject": 10, "estimatedUSD": ledger.estimatedSpent - before,
                                   "apiUsed": true, "userScreenUsed": false])
        } catch {
            return report(false, reason: "verification_request_failed", fields: ["errorCode": (error as NSError).code])
        }
    }

    private enum SmokeError: Error { case capture, decode, pixels }

    /// Crop in image coordinates first, then inspect a small RGBA bitmap. The
    /// maximum luminance sees a thin antialiased core without relying on an
    /// assumed native display pixel format or the crop's internal row order.
    private static func brightness(_ image: CGImage, at point: CGPoint, displayBounds: CGRect) throws -> Double {
        let sx = CGFloat(image.width) / displayBounds.width
        let sy = CGFloat(image.height) / displayBounds.height
        let center = CGPoint(x: (point.x - displayBounds.minX) * sx, y: (point.y - displayBounds.minY) * sy)
        let radius = ceil(5 * max(sx, sy))
        let rect = CGRect(x: floor(center.x - radius), y: floor(center.y - radius),
                          width: radius * 2 + 1, height: radius * 2 + 1)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !rect.isEmpty, let crop = image.cropping(to: rect) else { throw SmokeError.pixels }
        let width = crop.width, height = crop.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let format: UInt32 = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let value: Double? = bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Double? in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: format) else { return nil }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            let pixels = raw.bindMemory(to: UInt8.self)
            var brightest = 0.0
            for index in stride(from: 0, to: pixels.count, by: 4) {
                let red = Double(pixels[index]) / 255
                let green = Double(pixels[index + 1]) / 255
                let blue = Double(pixels[index + 2]) / 255
                let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
                brightest = max(brightest, luminance)
            }
            return brightest
        }
        guard let value else { throw SmokeError.pixels }
        return value
    }

    private static func report(_ passed: Bool, reason: String, fields: [String: Any] = [:]) -> Int32 {
        var values = fields
        values["passed"] = passed
        values["reason"] = reason
        if let data = try? JSONSerialization.data(withJSONObject: values, options: .sortedKeys),
           let text = String(data: data, encoding: .utf8) { print("TRAIL_CAPTURE_SMOKE " + text) }
        return passed ? 0 : 1
    }
}

@MainActor
private final class TrailCaptureFixtureView: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.045, alpha: 1).setFill()
        bounds.fill()
    }
}
