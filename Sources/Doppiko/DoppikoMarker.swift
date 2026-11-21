import CoreGraphics
import Foundation

/// The ink point is the mouse coordinate. Everything that moves is drawn behind it.
struct SwiftletPose: Equatable {
    var wing: CGFloat = 0
    var blink: CGFloat = 0
    var beak: CGFloat = 0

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

    static func landingBlink(at elapsed: TimeInterval) -> CGFloat {
        guard elapsed > 0.05, elapsed < 0.25 else { return 0 }
        return CGFloat(pow(sin(.pi * (elapsed - 0.05) / 0.2), 2))
    }
}

enum DoppikoMarker {
    static let amber = CGColor(srgbRed: 0.99, green: 0.765, blue: 0.28, alpha: 1)
    static let ink = CGColor(srgbRed: 0.115, green: 0.10, blue: 0.085, alpha: 1)
    static let contact = CGPath(ellipseIn: CGRect(x: -2.4, y: -2.4, width: 4.8, height: 4.8), transform: nil)

    /// Three printing plates shared by the native pointer, Dock icon and exported artwork.
    static func paths(for pose: SwiftletPose) -> (body: CGPath, feather: CGPath, eye: CGPath) {
        let lift = max(-1, min(1, pose.wing)) * 4
        let bill = max(0, min(1, pose.beak)) * 4.5
        let outline = CGMutablePath()
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        outline.move(to: p(4.9, 3.9))
        outline.addQuadCurve(to: p(5.7, 3.5), control: p(4.7, 3))
        outline.addLine(to: p(10.9, 6.6))
        // The high pinion and the low, forked tail give the bird its swept silhouette.
        outline.addCurve(to: p(22, 8.4), control1: p(15.6, 2.8), control2: p(19.9, 4.3))
        outline.addCurve(to: p(34.4, 2.1 - lift), control1: p(25.6, 8), control2: p(31.5, 4.6 - lift))
        outline.addQuadCurve(to: p(35.1, 3.1 - lift), control: p(35.5, 1.4 - lift))
        outline.addQuadCurve(to: p(29.1, 15.8), control: p(34.3, 10.6 - lift * 0.7))
        outline.addLine(to: p(34.2, 13.5))
        outline.addQuadCurve(to: p(34.9, 14.5), control: p(35.5, 12.9))
        outline.addCurve(to: p(18, 26.7), control1: p(31.4, 21.7), control2: p(25.6, 26.8))
        outline.addCurve(to: p(7.5, 15.2 + bill * 0.25), control1: p(10.4, 26.7), control2: p(7.1, 22))
        outline.addLine(to: p(4.8, 6.2 + bill))
        outline.addLine(to: p(9.7, 11.3))
        outline.closeSubpath()

        let feather = CGMutablePath()
        feather.move(to: p(16.8, 17.2))
        feather.addCurve(to: p(30.4, 8.0 - lift * 0.6), control1: p(21.2, 18.2), control2: p(27.3, 12.3 - lift * 0.4))
        feather.addCurve(to: p(21.1, 20.6), control1: p(28.0, 14.6), control2: p(24.7, 20))
        feather.addQuadCurve(to: p(16.8, 17.2), control: p(17.4, 21.6))
        feather.closeSubpath()

        let height = 3.9 - 2.7 * max(0, min(1, pose.blink))
        let eye = CGPath(roundedRect: CGRect(x: 12.8, y: 10.7 - height / 2, width: 3.3, height: height),
                         cornerWidth: 1.65, cornerHeight: height / 2, transform: nil)
        return (outline, feather, eye)
    }

    static func draw(in context: CGContext, pose: SwiftletPose = .init()) {
        let plates = paths(for: pose)
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(amber)
        context.setStrokeColor(ink)
        context.setLineWidth(1.15)
        context.setLineJoin(.round)
        context.addPath(plates.body)
        context.addPath(contact)
        context.drawPath(using: .fillStroke)
        context.setFillColor(ink)
        context.addPath(plates.feather)
        context.addPath(plates.eye)
        context.fillPath()
    }
}
