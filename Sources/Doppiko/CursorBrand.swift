import SwiftUI
import CoreGraphics

/// Desktop geometry has an explicit zero hotspot. It stays at the actual
/// input coordinate throughout the squash, lean and release poses.
enum DesktopCursorGlyph {
    static let body: CGPath = {
        let path = CGMutablePath()
        path.move(to: .zero)
        path.addCurve(to: CGPoint(x: 23.6, y: 16.7),
                      control1: CGPoint(x: 7.1, y: 4.5), control2: CGPoint(x: 16.1, y: 11))
        path.addQuadCurve(to: CGPoint(x: 23.2, y: 17.8), control: CGPoint(x: 25.1, y: 17.7))
        path.addLine(to: CGPoint(x: 13.9, y: 18.2))
        path.addLine(to: CGPoint(x: 19.4, y: 27.5))
        path.addQuadCurve(to: CGPoint(x: 18.9, y: 29.1), control: CGPoint(x: 20.1, y: 28.6))
        path.addLine(to: CGPoint(x: 15.2, y: 31.1))
        path.addQuadCurve(to: CGPoint(x: 13.8, y: 30.6), control: CGPoint(x: 14.2, y: 31.8))
        path.addLine(to: CGPoint(x: 8, y: 20.6))
        path.addLine(to: CGPoint(x: 1.6, y: 26))
        path.addQuadCurve(to: CGPoint(x: 0.3, y: 25.4), control: CGPoint(x: 0.3, y: 26.8))
        path.closeSubpath()
        return path
    }()

    static let fold: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 8.7, y: 16.3))
        path.addLine(to: CGPoint(x: 13.9, y: 18.2))
        path.addLine(to: CGPoint(x: 19.4, y: 27.5))
        path.addQuadCurve(to: CGPoint(x: 18.9, y: 29.1), control: CGPoint(x: 20.1, y: 28.6))
        path.addLine(to: CGPoint(x: 15.2, y: 31.1))
        path.addQuadCurve(to: CGPoint(x: 13.8, y: 30.6), control: CGPoint(x: 14.2, y: 31.8))
        path.addLine(to: CGPoint(x: 8, y: 20.6))
        path.addQuadCurve(to: CGPoint(x: 8.7, y: 16.3), control: CGPoint(x: 11, y: 19.2))
        path.closeSubpath()
        return path
    }()

    static func transform(anchor: CGPoint, scale: CGFloat, stretch: CGFloat, lean: CGFloat) -> CGAffineTransform {
        // Area is preserved during a small press/stretch; zero stays zero.
        let vertical = min(1.06, max(0.94, stretch))
        return CGAffineTransform(a: cos(lean) * scale / vertical, b: sin(lean) * scale / vertical,
                                 c: -sin(lean) * scale * vertical, d: cos(lean) * scale * vertical,
                                 tx: anchor.x, ty: anchor.y)
    }
}

/// A finite, time-based presentation spring. Settled values snap exactly so
/// the renderer can stop its frame timer instead of burning CPU while idle.
struct AICursorRenderPose: Equatable {
    var scale: CGFloat = 1
    var stretch: CGFloat = 1
    var lean: CGFloat = 0
    var visibility: CGFloat = 1
    var captionOpacity: CGFloat = 0
    var character = EchoPose()

    @discardableResult
    mutating func advance(toward target: Self, elapsed: TimeInterval) -> Bool {
        let elapsed = min(1.0 / 15, max(1.0 / 240, elapsed.isFinite ? elapsed : 1.0 / 60))
        var settling = false
        func step(_ current: CGFloat, _ desired: CGFloat, response: Double) -> CGFloat {
            let next = current + (desired - current) * CGFloat(1 - exp(-response * elapsed))
            if abs(next - desired) <= 0.0005 { return desired }
            settling = true
            return next
        }
        scale = step(scale, target.scale, response: 34)
        stretch = step(stretch, target.stretch, response: 30)
        lean = step(lean, target.lean, response: 24)
        visibility = step(visibility, target.visibility, response: 29)
        captionOpacity = step(captionOpacity, target.captionOpacity, response: 27)
        character.offset = step(character.offset, target.character.offset, response: 24)
        character.squeeze = step(character.squeeze, target.character.squeeze, response: 42)
        character.voiceLevel = step(character.voiceLevel, target.character.voiceLevel, response: 36)
        return settling
    }
}

/// Static while idle. Hover and real microphone input move only this tiny
/// vector layer; there is no timer, particle emitter, blur, or idle frame loop.
struct DoppikoCursorMark: View {
    var size: CGFloat = 22
    var active = false
    var reducedMotion = false
    var level: Double = 0
    var speaking = false
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion
    @Environment(\.doppikoDepthEnabled) private var depthEnabled
    @State private var hovered = false

    private var motionDisabled: Bool { reducedMotion || systemReducedMotion }
    private var signal: CGFloat {
        guard active, !motionDisabled, level.isFinite else { return 0 }
        return CGFloat(min(1, max(0, level)))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !speaking || motionDisabled)) { timeline in
            character(voice: speaking && !motionDisabled ? EchoPose.voice(at: timeline.date.timeIntervalSinceReferenceDate) : 0)
        }
        .frame(width: max(1, size), height: max(1, size))
        .rotationEffect(.degrees(motionDisabled ? 0 : active ? -4 - Double(signal) * 1.5 : hovered ? -2 : 0))
        .rotation3DEffect(.degrees(motionDisabled || !depthEnabled ? 0 : hovered ? 8 : active ? 4 : 0),
                          axis: (x: 0.25, y: -0.75, z: 0), perspective: 0.35)
        .scaleEffect(motionDisabled ? 1 : 1 + (hovered ? 0.025 : 0) + signal * 0.035)
        .animation(motionDisabled ? nil : .spring(response: 0.38, dampingFraction: 0.82), value: active)
        .animation(motionDisabled ? nil : .spring(response: 0.38, dampingFraction: 0.82), value: hovered)
        .animation(motionDisabled ? nil : .easeOut(duration: 0.1), value: signal)
        .onHover { hovered = $0 }
        .accessibilityHidden(true)
    }

    private func character(voice: CGFloat) -> some View {
        Canvas { canvas, bounds in
            canvas.withCGContext { context in
                let scale = min(bounds.width / 41, bounds.height / 32)
                context.translateBy(x: (bounds.width - 41 * scale) / 2 + 4 * scale,
                                    y: (bounds.height - 32 * scale) / 2 + 4 * scale)
                context.scaleBy(x: scale, y: scale)
                let offset: CGFloat = motionDisabled ? 0 : hovered ? 0.8 : active ? 0.35 + 0.65 * signal : 0
                DoppikoMarker.draw(in: context, pose: EchoPose(offset: offset, voiceLevel: voice))
            }
        }
    }
}
