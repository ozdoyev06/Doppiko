import CoreGraphics
import Foundation

/// Shared motion geometry keeps visual feedback and actual HID positions on
/// the same path. No animation-only cursor can diverge from the click target.
enum DesktopCursorPhase: Equatable { case idle, moving, pressed, dragging }

enum DesktopMotion {
    /// Pose transforms never displace the input tip at local zero.
    static func cursorTransform(anchor: CGPoint, scale: CGFloat, lean: CGFloat) -> CGAffineTransform {
        let c = cos(lean) * scale, s = sin(lean) * scale
        return CGAffineTransform(a: c, b: s, c: -s, d: c, tx: anchor.x, ty: anchor.y)
    }

    static func cursorLean(delta: CGPoint) -> CGFloat {
        guard delta.x.isFinite, delta.y.isFinite else { return 0 }
        return min(1, max(-1, delta.x / 14)) * 0.10
    }

    static func ease(_ progress: Double) -> Double {
        let t = min(1, max(0, progress.isFinite ? progress : 0))
        return t * t * t * (t * (t * 6 - 15) + 10)
    }

    static func duration(distance: CGFloat, reducedMotion: Bool) -> Double {
        guard !reducedMotion, distance.isFinite, distance > 1 else { return 0 }
        return min(0.36, max(0.09, Double(distance) / 4000 + 0.045))
    }

    static func approachPath(from start: CGPoint, to end: CGPoint, displayBounds: CGRect?) -> [CGPoint] {
        let dx = end.x - start.x, dy = end.y - start.y
        let distance = hypot(dx, dy)
        guard distance.isFinite, distance > 45, let displayBounds else { return [start, end] }
        let bend = min(20, distance * 0.075)
        let path = (0...12).map { index in
            let t = CGFloat(index) / 12
            let arc = sin(.pi * t) * bend
            return CGPoint(x: start.x + dx * t - dy / distance * arc,
                           y: start.y + dy * t + dx / distance * arc)
        }
        guard path.allSatisfy(displayBounds.contains) else { return [start, end] }
        return [start] + path.dropFirst().dropLast() + [end]
    }

    static func drawingDuration(distance: CGFloat, reducedMotion: Bool) -> Double {
        guard !reducedMotion, distance.isFinite, distance > 0 else { return 0 }
        return min(0.80, max(0.18, Double(distance) / 2600 + 0.08))
    }

    static func length(of points: [CGPoint]) -> CGFloat {
        guard points.count > 1 else { return 0 }
        return zip(points, points.dropFirst()).reduce(0) { length, pair in
            length + hypot(pair.1.x - pair.0.x, pair.1.y - pair.0.y)
        }
    }

    static func point(on points: [CGPoint], progress: Double) -> CGPoint {
        guard let first = points.first, let last = points.last else { return .zero }
        let t = min(1, max(0, progress.isFinite ? progress : 0))
        if t == 0 { return first }
        if t == 1 { return last }
        let length = length(of: points)
        guard length > 0 else { return last }
        var remaining = length * t
        for (a, b) in zip(points, points.dropFirst()) {
            let segment = hypot(b.x - a.x, b.y - a.y)
            if remaining <= segment, segment > 0 {
                let fraction = remaining / segment
                return CGPoint(x: a.x + (b.x - a.x) * fraction,
                               y: a.y + (b.y - a.y) * fraction)
            }
            remaining -= segment
        }
        return last
    }
}

/// One canonical polyline is used for both the painted stroke and its cursor.
/// Points are logical display coordinates with a top-left origin.
enum DesktopDrawingGeometry {
    static func trace(shape: String, points: [CGPoint]) -> [CGPoint] {
        guard points.count >= 2, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              let first = points.first, let last = points.last else { return [] }
        if shape == "circle" || shape == "rect" || shape == "rectangle" {
            let rect = CGRect(x: min(first.x,last.x), y: min(first.y,last.y),
                              width: abs(last.x-first.x), height: abs(last.y-first.y))
            guard rect.width > 0, rect.height > 0 else { return [] }
            if shape == "circle" {
                let rawCount = Int(ceil(.pi * (rect.width + rect.height) / 10))
                let count = min(160, max(48, ((rawCount + 3) / 4) * 4))
                var result = (0..<count).map { index -> CGPoint in
                    let angle = -.pi / 2 + CGFloat(index) / CGFloat(count) * .pi * 2
                    return CGPoint(x: rect.midX + cos(angle) * rect.width / 2,
                                   y: rect.midY + sin(angle) * rect.height / 2)
                }
                result[0] = CGPoint(x: rect.midX, y: rect.minY)
                result.append(result[0])
                return result
            }
            let radius = min(9, min(rect.width, rect.height) / 2)
            var result = [CGPoint(x: rect.minX + radius, y: rect.minY)]
            func arc(center: CGPoint, from: CGFloat) {
                for index in 0...8 {
                    let angle = from + CGFloat(index) / 8 * .pi / 2
                    result.append(CGPoint(x: center.x + cos(angle)*radius,
                                          y: center.y + sin(angle)*radius))
                }
            }
            arc(center: CGPoint(x: rect.maxX-radius, y: rect.minY+radius), from: -.pi/2)
            arc(center: CGPoint(x: rect.maxX-radius, y: rect.maxY-radius), from: 0)
            arc(center: CGPoint(x: rect.minX+radius, y: rect.maxY-radius), from: .pi/2)
            arc(center: CGPoint(x: rect.minX+radius, y: rect.minY+radius), from: .pi)
            result.append(result[0])
            return result
        }
        guard DesktopMotion.length(of: points) > 0 else { return [] }
        if shape == "arrow" {
            let previous = points.dropLast().last(where: { $0 != last }) ?? first
            let angle = atan2(last.y-previous.y,last.x-previous.x)
            let a = CGPoint(x: last.x-cos(angle - .pi/6)*13,y:last.y-sin(angle - .pi/6)*13)
            let b = CGPoint(x: last.x-cos(angle + .pi/6)*13,y:last.y-sin(angle + .pi/6)*13)
            return points + [a,last,b]
        }
        return points
    }
}
