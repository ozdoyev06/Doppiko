import CoreGraphics
import Foundation

struct PointerGestureRegion: Equatable {
    var bounds: CGRect
    var samples: [PointerSample]
    var startedAt: Double
    var endedAt: Double
    var denseContour: [PointerSample]? = nil
    var kind: Kind = .loop
    enum Kind: String, Codable { case loop, hover, click, point, rectangle }
}

struct DesktopFocusImage {
    let data: Data
    let region: CGRect
    let objectIndices: [Int]
    var dataURL: String { "data:image/jpeg;base64," + data.base64EncodedString() }
}

/// A voice shortcut alone is not a pointing gesture. A click still selects a parked target.
struct HeldPointerMovement {
    private var origin: CGPoint?
    private var moved = false

    mutating func movedTo(_ point: CGPoint) -> Bool {
        if let origin {
            if hypot(point.x - origin.x, point.y - origin.y) > 7 { moved = true }
        } else { origin = point }
        return moved
    }
}

/// Dense movement stays bounded while completed objects survive long speech.
/// Closure detection is linear per accepted sample, not quadratic per frame.
struct PointerGestureSession {
    private(set) var samples: [PointerSample] = []
    private(set) var regions: [PointerGestureRegion] = []
    static let maximumSamples = 768
    var visibleRegions: ArraySlice<PointerGestureRegion> { regions[sceneStart...] }
    private var sceneStart = 0
    private var lastLoopEnd: Double?
    private var anchor: PointerSample?
    private var dwellRecorded = false

    /// Scrolling or changing windows invalidates coordinates, even when the next object occupies the same pixels.
    mutating func beginScene() {
        sceneStart = regions.count
        samples.removeAll(keepingCapacity: true)
        lastLoopEnd = nil
        anchor = nil
        dwellRecorded = false
    }

    /// Repeated clock samples are useful for hovering, but must never add stationary dots to the contour.
    @discardableResult mutating func observeRest(_ sample: PointerSample, click: Bool = false) -> PointerGestureRegion? {
        guard sample.x.isFinite, sample.y.isFinite, sample.elapsed.isFinite else { return nil }
        let start = anchor ?? sample
        let moved = hypot(sample.x - start.x, sample.y - start.y) > 7
        if moved || anchor == nil { anchor = sample; dwellRecorded = false }
        guard click || (!moved && !dwellRecorded && sample.elapsed - start.elapsed >= 0.48) else { return nil }
        dwellRecorded = true
        let point = CGPoint(x: sample.x, y: sample.y)
        if let last = regions[sceneStart...].last,
           last.bounds.insetBy(dx: -7, dy: -7).contains(point) { return nil }
        let area = CGRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24)
        let region = PointerGestureRegion(bounds: area, samples: [sample], startedAt: click ? sample.elapsed : start.elapsed,
                                          endedAt: sample.elapsed, kind: click ? .click : .hover)
        regions.append(region)
        return region
    }

    mutating func finishOpenPoint() -> PointerGestureRegion? {
        guard visibleRegions.isEmpty, let first = samples.first, let last = samples.last,
              hypot(last.x - first.x, last.y - first.y) >= 12 else { return nil }
        let target = PointerGestureRegion(bounds: CGRect(x: last.x - 12, y: last.y - 12, width: 24, height: 24),
            samples: [last], startedAt: last.elapsed, endedAt: last.elapsed, kind: .point)
        regions.append(target)
        return target
    }

    mutating func reset() { regions.removeAll(keepingCapacity: true); beginScene() }
    @discardableResult mutating func append(_ sample: PointerSample) -> PointerGestureRegion? {
        guard sample.x.isFinite, sample.y.isFinite, sample.elapsed.isFinite else { return nil }
        if let previous = samples.last {
            guard sample.elapsed >= previous.elapsed else { return nil }
            if hypot(sample.x - previous.x, sample.y - previous.y) < 0.5 { return nil }
        }
        samples.append(sample)
        if samples.count > Self.maximumSamples { samples.removeFirst(samples.count - Self.maximumSamples) }
        let geometry = PointerGestureGeometry(points: samples.map { CGPoint(x: $0.x, y: $0.y) })
        guard let range = geometry.closedLoopEnding(at: samples.count - 1) else { return nil }
        let contour = Array(samples[range])
        guard let bounds = PointerGestureGeometry.boundingBox(contour.map { CGPoint(x: $0.x, y: $0.y) }) else { return nil }
        // A completed object's contour must not become the approach stroke
        // of another object. Otherwise the large combined bounding diagonal
        // relaxes closure tolerance and invents a bridge between two circles.
        // Reusing the old contour is valid only to refine that same object;
        // a genuinely new larger gesture starts after the completed frontier.
        if let frontier = lastLoopEnd,
           let start = contour.first?.elapsed, start <= frontier,
           !regions[sceneStart...].contains(where: { $0.kind == .loop && Self.sameObject($0.bounds, bounds) }) {
            return nil
        }
        let region = PointerGestureRegion(bounds: bounds, samples: Self.compact(contour, maximum: 24),
            startedAt: contour.first?.elapsed ?? sample.elapsed, endedAt: sample.elapsed, denseContour: contour)
        lastLoopEnd = sample.elapsed
        if let index = regions[sceneStart...].lastIndex(where: { $0.kind == .loop && Self.sameObject($0.bounds, bounds) }) {
            let start = regions[index].startedAt
            regions[index] = region
            regions[index].startedAt = start
        } else {
            regions.append(region)
            return region
        }
        return nil
    }
    static func sameObject(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = a.intersection(b)
        guard !overlap.isNull else { return false }
        let area = overlap.width * overlap.height
        let union = a.width * a.height + b.width * b.height - area
        return union > 0 && area / union > 0.58
    }
    static func compact(_ points: [PointerSample], maximum: Int) -> [PointerSample] {
        guard maximum > 1, points.count > maximum else { return points }
        return (0..<maximum).map { points[Int((Double($0) * Double(points.count - 1) / Double(maximum - 1)).rounded())] }
    }
}

extension PointerGestureGeometry {
    func closedLoopEnding(at endIndex: Int) -> ClosedRange<Int>? {
        guard endIndex >= 5, endIndex < points.count else { return nil }
        let end = points[endIndex]
        var minX = end.x, maxX = end.x, minY = end.y, maxY = end.y
        var length = CGFloat.zero, twiceArea = CGFloat.zero
        for start in stride(from: endIndex - 1, through: 0, by: -1) {
            let first = points[start], next = points[start + 1]
            minX = min(minX, first.x); maxX = max(maxX, first.x)
            minY = min(minY, first.y); maxY = max(maxY, first.y)
            twiceArea += (first.x-end.x)*(next.y-end.y) - (next.x-end.x)*(first.y-end.y)
            length += hypot(first.x - next.x, first.y - next.y)
            guard endIndex - start >= 5, maxX - minX >= 5, maxY - minY >= 5 else { continue }
            let diagonal = hypot(maxX - minX, maxY - minY)
            if hypot(first.x - end.x, first.y - end.y) <= max(5, diagonal * 0.18),
               abs(twiceArea) > 0.30 * (maxX-minX) * (maxY-minY),
               length >= max(20, diagonal * 2.1) { return start...endIndex }
        }
        return nil
    }
}
