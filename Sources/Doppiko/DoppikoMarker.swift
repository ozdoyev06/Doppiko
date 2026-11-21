import CoreGraphics
import Foundation
import ImageIO

/// The ink point is the mouse coordinate. Everything that moves is drawn behind it.
struct EchoPose: Equatable {
    var offset: CGFloat = 0
    var squeeze: CGFloat = 0
    var voiceLevel: CGFloat = 0

    static func voice(at elapsed: TimeInterval) -> CGFloat {
        guard elapsed.isFinite, elapsed >= 0 else { return 0 }
        // A two-beat phrase with a closed rest; animated only during audible playback.
        let beat = elapsed.truncatingRemainder(dividingBy: 0.76)
        func pulse(_ start: Double, _ length: Double) -> Double {
            guard beat > start, beat < start + length else { return 0 }
            return pow(sin(.pi * (beat - start) / length), 2)
        }
        return CGFloat(pulse(0, 0.27) + 0.75 * pulse(0.32, 0.22))
    }

    static func landingPulse(at elapsed: TimeInterval) -> CGFloat {
        guard elapsed > 0.05, elapsed < 0.25 else { return 0 }
        return CGFloat(pow(sin(.pi * (elapsed - 0.05) / 0.2), 2))
    }
}

enum DoppikoMarker {
    static let terracotta = CGColor(srgbRed: 0.81, green: 0.43, blue: 0.30, alpha: 1)
    static let ink = CGColor(srgbRed: 0.15, green: 0.13, blue: 0.115, alpha: 1)
    static let contact = CGPath(ellipseIn: CGRect(x: -2.3, y: -2.3, width: 4.6, height: 4.6), transform: nil)

    /// A slanted D and the returning curve of its echo. The counter is open to the surface underneath.
    static func paths(for pose: EchoPose) -> (letter: CGPath, echo: CGPath) {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        let compression = 1.8 * min(1, max(0, pose.squeeze))
        let letter = CGMutablePath()
        letter.move(to: p(6, 6 + compression))
        letter.addLine(to: p(14.2, 4.4 + compression))
        letter.addCurve(to: p(16.4, 25.7 - compression), control1: p(28, 1 + compression), control2: p(32, 22 - compression))
        letter.addLine(to: p(6, 28 - compression))
        letter.closeSubpath()
        letter.move(to: p(12.4, 10.7 + compression * 0.4))
        letter.addLine(to: p(12.4, 20.8 - compression * 0.4))
        letter.addCurve(to: p(12.4, 10.7 + compression * 0.4), control1: p(23.2, 19), control2: p(21.7, 8.4))
        letter.closeSubpath()

        let spread = 1.6 * min(1, max(-1, pose.offset)) + 2.0 * min(1, max(0, pose.voiceLevel))
        let echo = CGMutablePath()
        echo.move(to: p(19.4 + spread, 2.3))
        echo.addCurve(to: p(28.1 + spread, 24.4), control1: p(37.8 + spread, -1.8), control2: p(41.2 + spread, 21.1))
        echo.addLine(to: p(23.1 + spread, 25.5))
        echo.addCurve(to: p(19.4 + spread, 2.3), control1: p(34.5 + spread, 17.7), control2: p(30.7 + spread, 5.0))
        echo.closeSubpath()
        return (letter, echo)
    }

    static let image: CGImage? = {
        let sources = [Bundle.main.url(forResource: "GlassFold", withExtension: "png"),
                       URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources/GlassFold.png")]
        for case let url? in sources {
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let image = CGImageSourceCreateImageAtIndex(src, 0, nil) { return image }
        }
        return nil
    }()

    static func draw(in context: CGContext, pose: EchoPose = .init(), solid: CGColor? = nil) {
        guard let image else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.interpolationQuality = .high
        context.rotate(by: pose.offset * 0.06)
        context.translateBy(x: 0, y: 29)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 30 + pose.voiceLevel, height: 30 - pose.squeeze))
    }
}
