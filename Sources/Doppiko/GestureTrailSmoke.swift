import AppKit
import CoreGraphics
import ImageIO
import QuartzCore
import UniformTypeIdentifiers

/// Explicit, offline visual QA. Images contain only synthetic product content;
/// no desktop capture, microphone, API call or hardware cursor event is used.
enum GestureTrailSmoke {
    @MainActor
    static func run() async -> Int32 {
        let began = ProcessInfo.processInfo.systemUptime
        do {
            let folder = try outputDirectory()
            let ages: [TimeInterval] = [0, 0.75, 2, 3.5, 4.6]
            let card = CGSize(width: 292, height: 240)
            let margin: CGFloat = 28, gap: CGFloat = 12, header: CGFloat = 76
            let size = CGSize(width: margin * 2 + card.width * 5 + gap * 4,
                              height: header + card.height * 2 + 82)
            let sheet = try bitmap(size: size)
            sheet.setFillColor(CGColor(gray: 0.075, alpha: 1))
            sheet.fill(CGRect(origin: .zero, size: size))
            label("Doppiko · a gesture that gently disappears", at: CGPoint(x: margin, y: size.height - 34),
                  color: .white, size: 20, context: sheet)
            label("Synthetic content · dark and light backgrounds · no screen capture", at: CGPoint(x: margin, y: size.height - 56),
                  color: NSColor(white: 0.6, alpha: 1), size: 12, context: sheet)
            var darkEnergy: [UInt64] = []
            var lightEnergy: [UInt64] = []
            for (row, light) in [false, true].enumerated() {
                let baseline = try scene(size: card, age: GestureTrail.lifetime + 1, light: light)
                for (column, age) in ages.enumerated() {
                    let image = try scene(size: card, age: age, light: light)
                    let energy = try difference(image, baseline)
                    if light { lightEnergy.append(energy) } else { darkEnergy.append(energy) }
                    let origin = CGPoint(x: margin + CGFloat(column) * (card.width + gap),
                                         y: size.height - header - CGFloat(row + 1) * (card.height + 34))
                    sheet.draw(image, in: CGRect(origin: origin, size: card))
                    let title = age == 0 ? "Fresh" : String(format: "+%.2g seconds", age)
                    label(title, at: CGPoint(x: origin.x + 4, y: origin.y - 21),
                          color: NSColor(white: 0.76, alpha: 1), size: 12, context: sheet)
                }
            }
            let contactURL = folder.appendingPathComponent("trail-contact-sheet.png")
            try write(try requiredImage(sheet), to: contactURL)
            let heroURL = folder.appendingPathComponent("trail-preview.png")
            try write(try scene(size: CGSize(width: 960, height: 540), age: 0, light: false), to: heroURL)
            let staticFadePassed = fadesMonotonically(darkEnergy) && fadesMonotonically(lightEnergy)
            let lifecycle = await checkLifecycle()
            let passed = staticFadePassed && lifecycle
            let report: [String: Any] = ["passed": passed, "staticFadePassed": staticFadePassed,
                                       "lifecyclePassed": lifecycle, "darkPixelEnergy": darkEnergy,
                                       "lightPixelEnergy": lightEnergy, "seconds": ProcessInfo.processInfo.systemUptime - began,
                                       "syntheticOnly": true, "apiCalls": 0, "microphoneOpened": false]
            let bytes = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
            try bytes.write(to: folder.appendingPathComponent("verification.json"), options: .atomic)
            print("TRAIL_SMOKE \(passed ? "PASS" : "FAIL") static_fade=\(staticFadePassed) lifecycle=\(lifecycle) api_calls=0 microphone=false")
            print("TRAIL_SMOKE contact_sheet=\(contactURL.path)")
            print("TRAIL_SMOKE preview=\(heroURL.path)")
            return passed ? 0 : 1
        } catch {
            print("TRAIL_SMOKE FAIL synthetic_render code=\((error as NSError).code)")
            return 1
        }
    }

    @MainActor
    private static func checkLifecycle() async -> Bool {
        guard let screen = NSScreen.main else { return false }
        let height = CGDisplayBounds(CGMainDisplayID()).height
        let center = CGPoint(x: screen.frame.midX, y: height - screen.frame.midY)
        let feedback = DesktopGestureFeedback()
        defer { feedback.end() }
        feedback.begin(reducedMotion: false)
        let now = ProcessInfo.processInfo.systemUptime
        for index in 0...40 {
            let fraction = Double(index) / 40
            let angle = fraction * Double.pi * 2
            feedback.update(point: CGPoint(x: center.x + cos(angle) * 70, y: center.y + sin(angle) * 54),
                            at: now - 0.4 + fraction * 0.4)
        }
        feedback.finish()
        guard feedback.isVisible else { return false }
        feedback.suspend()
        guard !feedback.isVisible else { return false }
        feedback.suspend()
        feedback.resume()
        guard !feedback.isVisible else { return false }
        feedback.resume()
        guard feedback.isVisible else { return false }
        try? await Task.sleep(nanoseconds: UInt64((GestureTrail.lifetime + 0.25) * 1_000_000_000))
        guard !feedback.isVisible else { return false }
        feedback.begin(reducedMotion: false)
        feedback.update(point: center)
        feedback.end()
        return !feedback.isVisible
    }

    @MainActor
    private static func scene(size: CGSize, age: TimeInterval, light: Bool) throws -> CGImage {
        let context = try bitmap(size: size)
        let background: CGFloat = light ? 0.94 : 0.045
        context.setFillColor(CGColor(gray: background, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let panel = CGRect(x: size.width * 0.10, y: size.height * 0.13,
                           width: size.width * 0.80, height: size.height * 0.70)
        context.setFillColor(CGColor(gray: light ? 1 : 0.085, alpha: 1))
        context.addPath(CGPath(roundedRect: panel, cornerWidth: 14, cornerHeight: 14, transform: nil))
        context.fillPath()
        context.setStrokeColor(CGColor(gray: light ? 0.85 : 0.16, alpha: 1))
        context.setLineWidth(1)
        context.addPath(CGPath(roundedRect: panel.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 14, cornerHeight: 14, transform: nil))
        context.strokePath()
        let textColor = NSColor(white: light ? 0.35 : 0.58, alpha: 1)
        let fontSize = max(11, size.width / 45)
        label("Point. Circle. Continue.", at: CGPoint(x: panel.minX + 18, y: panel.maxY - fontSize * 2.4),
              color: textColor, size: fontSize, context: context)
        let target = CGRect(x: size.width * 0.36, y: size.height * 0.32,
                            width: size.width * 0.29, height: size.height * 0.23)
        context.setFillColor(CGColor(gray: light ? 0.94 : 0.12, alpha: 1))
        context.addPath(CGPath(roundedRect: target, cornerWidth: 9, cornerHeight: 9, transform: nil))
        context.fillPath()
        let title = "Your focus" as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
                                                        .foregroundColor: textColor]
        let textSize = title.size(withAttributes: attributes)
        label(title as String, at: CGPoint(x: target.midX - textSize.width / 2, y: target.midY - textSize.height / 2),
              color: textColor, size: fontSize, context: context)
        var trail = GestureTrail()
        let finishTime: TimeInterval = 100
        let center = CGPoint(x: target.midX, y: target.midY)
        let radius = CGSize(width: size.width * 0.205, height: size.height * 0.205)
        for index in 0...90 {
            let fraction = Double(index) / 90
            let angle = Double.pi + fraction * Double.pi * 2
            _ = trail.append(point: CGPoint(x: center.x + cos(angle) * radius.width,
                                            y: center.y + sin(angle) * radius.height),
                             at: finishTime - 1.15 + fraction * 1.15)
        }
        let renderer = GestureTrailRenderer()
        renderer.layer.frame = CGRect(origin: .zero, size: size)
        renderer.update(chunks: trail.chunks(at: finishTime + age), at: finishTime + age,
                        animated: false, reducedMotion: false)
        renderer.layer.render(in: context)
        renderer.clear()
        return try requiredImage(context)
    }

    private static func bitmap(size: CGSize) throws -> CGContext {
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw SmokeError.bitmap }
        return context
    }

    private static func requiredImage(_ context: CGContext) throws -> CGImage {
        guard let image = context.makeImage() else { throw SmokeError.bitmap }
        return image
    }

    @MainActor
    private static func label(_ text: String, at point: CGPoint, color: NSColor, size: CGFloat, context: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (text as NSString).draw(at: point, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium),
                                                          .foregroundColor: color])
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func difference(_ image: CGImage, _ baseline: CGImage) throws -> UInt64 {
        guard let data = image.dataProvider?.data, let base = baseline.dataProvider?.data,
              CFDataGetLength(data) == CFDataGetLength(base),
              let pixels = CFDataGetBytePtr(data), let original = CFDataGetBytePtr(base) else { throw SmokeError.bitmap }
        return (0..<CFDataGetLength(data)).reduce(0) { $0 + UInt64(abs(Int(pixels[$1]) - Int(original[$1]))) }
    }

    private static func fadesMonotonically(_ energy: [UInt64]) -> Bool {
        energy.count == 5 && energy[0] > 100 && energy[4] == 0 && zip(energy, energy.dropFirst()).allSatisfy { pair in pair.0 >= pair.1 }
    }

    private static func write(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw SmokeError.output }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw SmokeError.output }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func outputDirectory() throws -> URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Doppiko/Diagnostics/Trail", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private enum SmokeError: Int, Error { case bitmap = 1, output = 2 }
}
