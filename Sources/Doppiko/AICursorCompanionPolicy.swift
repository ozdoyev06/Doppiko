import CoreGraphics
import Foundation

/// Idle following is presentation only. Action ownership always wins over
/// hardware movement, including during result and speech captions.
struct AICursorCompanionOwnership {
    var enabled = false
    var actionOwned = false
    var userPointing = false
    var canvasDrawing = false
    var suspensionDepth = 0
    var environmentAvailable = true

    var followsHardware: Bool {
        enabled && !actionOwned && !userPointing && !canvasDrawing && suspensionDepth == 0 && environmentAvailable
    }
    var mayPresent: Bool {
        (enabled || actionOwned) && !userPointing && !canvasDrawing && suspensionDepth == 0 && environmentAvailable
    }
}

enum AICursorCompanionPolicy {
    /// Keep both pointers distinct. Flip at monitor edges, including displays
    /// above or to the left of the primary display; never warp the real mouse.
    static func target(for hardware: CGPoint, display: CGRect, scale: CGFloat) -> CGPoint {
        let width = 36 * scale + 10, height = 38 * scale + 10
        let x = hardware.x + 17 + width < display.maxX - 8
            ? hardware.x + 17 : hardware.x - width - 15
        let y = hardware.y + 17 + height < display.maxY - 8
            ? hardware.y + 17 : hardware.y - height - 15
        return CGPoint(x: min(max(display.minX + 8, x), max(display.minX + 8, display.maxX - width - 8)),
                       y: min(max(display.minY + 8, y), max(display.minY + 8, display.maxY - height - 8)))
    }

    /// Position the bird's centre on an ellipse around the system hotspot.
    /// Keep its entire silhouette inside the active display at its edges.
    static func orbit(around mouse: CGPoint, display: CGRect, scale: CGFloat, time: TimeInterval) -> CGPoint {
        let angle = (time.truncatingRemainder(dividingBy: 6.4) / 6.4) * 2 * .pi
        let radius = 19 + 8 * scale
        let x = mouse.x + radius * cos(angle) - 12 * scale
        let y = mouse.y + radius * 0.87 * sin(angle) - 12 * scale
        let clearance = min(mouse.x - display.minX, display.maxX - mouse.x,
                            mouse.y - display.minY, display.maxY - mouse.y)
        let margin = radius + 22 * scale + 4
        guard clearance < margin + 10 else { return CGPoint(x: x, y: y) }
        let resting = target(for: mouse, display: display, scale: scale)
        let blend = max(0, (clearance - margin) / 10)
        return CGPoint(x: resting.x + (x - resting.x) * blend,
                       y: resting.y + (y - resting.y) * blend)
    }

    /// Time-based, non-overshooting catch-up.
    static func step(from position: CGPoint, toward target: CGPoint, elapsed: TimeInterval,
                     reducedMotion: Bool) -> (position: CGPoint, settled: Bool) {
        guard !reducedMotion else { return (target, true) }
        let distance = hypot(target.x - position.x, target.y - position.y)
        guard distance > 0.25 else { return (target, true) }
        let delta = min(1.0 / 15, max(1.0 / 240, elapsed.isFinite ? elapsed : 1.0 / 60))
        let blend = CGFloat(1 - exp(-18 * delta))
        let next = CGPoint(x: position.x + (target.x - position.x) * blend,
                           y: position.y + (target.y - position.y) * blend)
        return (next, false)
    }
}
