import CoreGraphics
import Foundation

/// The outline is shared by painting and cursor sampling: the nib and the
/// newest stroke endpoint always use the same arc-length calculation.
enum CanvasStrokeGeometry {
    static func outline(_ shape: CanvasShape) -> [CGPoint] {
        switch shape.kind {
        case .path:
            let points = shape.points.map { CGPoint(x: $0.x, y: $0.y) }
            return shape.closed && !points.isEmpty ? points + [points[0]] : points
        case .rect:
            return [(shape.x, shape.y), (shape.x + shape.width, shape.y),
                    (shape.x + shape.width, shape.y + shape.height), (shape.x, shape.y + shape.height),
                    (shape.x, shape.y)].map { CGPoint(x: $0.0, y: $0.1) }
        case .ellipse:
            return (0...80).map { index in
                let angle = Double(index) / 80 * 2 * Double.pi - Double.pi / 2
                return CGPoint(x: shape.x + shape.width / 2 + cos(angle) * shape.width / 2,
                               y: shape.y + shape.height / 2 + sin(angle) * shape.height / 2)
            }
        case .text:
            return [CGPoint(x: shape.x, y: shape.y + shape.fontSize)]
        }
    }

    static func length(of points: [CGPoint]) -> CGFloat {
        zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    static func prefix(_ points: [CGPoint], progress: Double) -> [CGPoint] {
        guard let first = points.first else { return [] }
        let progress = progress.isFinite ? min(1, max(0, progress)) : 0
        if progress >= 1 { return points }
        var result = [first]
        var remaining = length(of: points) * progress
        for (start, end) in zip(points, points.dropFirst()) {
            let distance = hypot(end.x - start.x, end.y - start.y)
            if distance <= remaining {
                result.append(end); remaining -= distance
            } else {
                let fraction = distance > 0 ? remaining / distance : 0
                result.append(CGPoint(x: start.x + (end.x - start.x) * fraction,
                                      y: start.y + (end.y - start.y) * fraction))
                break
            }
        }
        return result
    }
}

struct CanvasAnimationFrame {
    let progress: [Double]
    let activeShapeIndex: Int?
    let cursorPoint: CGPoint?
    let isDrawing: Bool
}

/// A short, sequential presentation of an already committed vector document.
/// Pen-up travel and ink share one clock; no physical desktop event is needed.
struct CanvasAnimationTimeline {
    private struct Step {
        let index: Int
        let travelStart: TimeInterval
        let strokeStart: TimeInterval
        let end: TimeInterval
        let from: CGPoint?
        let points: [CGPoint]
    }
    private let shapeCount: Int
    private let animatedStart: Int
    private let steps: [Step]
    let duration: TimeInterval

    init(shapes: [CanvasShape], animatingFrom index: Int?, reducedMotion: Bool, durationScale: Double = 1,
         textEndPoints: [Int: CGPoint] = [:]) {
        shapeCount = shapes.count
        animatedStart = min(shapes.count, max(0, index ?? shapes.count))
        let scale = durationScale.isFinite ? min(2, max(0.1, durationScale)) : 1
        guard !reducedMotion, animatedStart < shapes.count else {
            steps = []; duration = 0; return
        }
        var provisional: [Step] = []
        var elapsed = 0.0
        var previous: CGPoint?
        for shapeIndex in animatedStart..<shapes.count {
            let shape = shapes[shapeIndex]
            var points = CanvasStrokeGeometry.outline(shape)
            if shape.kind == .text, let end = textEndPoints[shapeIndex] { points.append(end) }
            let travel = previous.flatMap { previous in points.first.map { hypot($0.x - previous.x, $0.y - previous.y) } } ?? 0
            let lift = previous == nil ? 0 : min(0.10, max(0.025, Double(travel) / 6000))
            let stroke = shape.kind == .text
                ? min(0.50, 0.14 + Double(shape.text.count) * 0.004)
                : min(0.48, max(0.12, Double(CanvasStrokeGeometry.length(of: points)) / 6500))
            provisional.append(Step(index: shapeIndex, travelStart: elapsed, strokeStart: elapsed + lift,
                                    end: elapsed + lift + stroke, from: previous, points: points))
            elapsed += lift + stroke
            previous = points.last
        }
        let factor = min(4, elapsed) / elapsed * scale
        steps = provisional.map { Step(index: $0.index, travelStart: $0.travelStart * factor,
                                       strokeStart: $0.strokeStart * factor, end: $0.end * factor,
                                       from: $0.from, points: $0.points) }
        duration = elapsed * factor
    }

    func frame(at elapsed: TimeInterval) -> CanvasAnimationFrame {
        guard !steps.isEmpty, elapsed.isFinite, elapsed < duration else {
            return .init(progress: Array(repeating: 1, count: shapeCount), activeShapeIndex: nil, cursorPoint: nil, isDrawing: false)
        }
        let elapsed = max(0, elapsed)
        var progress = (0..<shapeCount).map { $0 < animatedStart ? 1.0 : 0.0 }
        for step in steps {
            if elapsed >= step.end { progress[step.index] = 1; continue }
            if elapsed < step.strokeStart, let from = step.from, let to = step.points.first {
                let raw = (elapsed - step.travelStart) / (step.strokeStart - step.travelStart)
                let eased = Self.ease(raw)
                return .init(progress: progress, activeShapeIndex: step.index,
                             cursorPoint: CGPoint(x: from.x + (to.x - from.x) * eased,
                                                  y: from.y + (to.y - from.y) * eased), isDrawing: false)
            }
            let raw = (elapsed - step.strokeStart) / (step.end - step.strokeStart)
            progress[step.index] = Self.ease(raw)
            return .init(progress: progress, activeShapeIndex: step.index,
                         cursorPoint: CanvasStrokeGeometry.prefix(step.points, progress: progress[step.index]).last,
                         isDrawing: true)
        }
        return .init(progress: progress, activeShapeIndex: nil, cursorPoint: nil, isDrawing: false)
    }

    private static func ease(_ value: Double) -> Double {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }
}

enum CanvasViewGeometry {
    static func drawingRect(in bounds: CGRect) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / CanvasShape.width, bounds.height / CanvasShape.height)
        return CGRect(x: bounds.midX - CanvasShape.width * scale / 2,
                      y: bounds.midY - CanvasShape.height * scale / 2,
                      width: CanvasShape.width * scale, height: CanvasShape.height * scale)
    }

    static func viewPoint(for logical: CGPoint, bounds: CGRect) -> CGPoint? {
        let rect = drawingRect(in: bounds)
        guard logical.x.isFinite, logical.y.isFinite, rect.width > 0, rect.height > 0,
              (0...CanvasShape.width).contains(logical.x), (0...CanvasShape.height).contains(logical.y) else { return nil }
        return CGPoint(x: rect.minX + logical.x / CanvasShape.width * rect.width,
                       y: rect.minY + logical.y / CanvasShape.height * rect.height)
    }

    static func quartzPoint(fromAppKitScreen point: CGPoint, mainDisplayHeight: CGFloat) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite, mainDisplayHeight.isFinite, mainDisplayHeight > 0 else { return nil }
        return CGPoint(x: point.x, y: mainDisplayHeight - point.y)
    }
}

/// Visual feedback only; this is deliberately not a mouse-down request.
struct CanvasDrawingCursorSample {
    let quartzPoint: CGPoint
    let isDrawing: Bool
}

enum CanvasTextProgress {
    static func visibleText(_ text: String, progress: Double) -> String {
        guard progress.isFinite else { return progress > 0 ? text : "" }
        let count = Int((Double(text.count) * min(1, max(0, progress))).rounded(.down))
        return String(text.prefix(count))
    }
}

/// Energy saving lowers refresh frequency, never suppresses task feedback.
/// Explicit accessibility Reduce Motion still disables animated strokes.
enum CanvasPresentationPolicy {
    static func frameInterval(lowPower: Bool) -> TimeInterval { lowPower ? 1.0 / 30 : 1.0 / 60 }
}
