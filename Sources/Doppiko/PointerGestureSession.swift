import CoreGraphics
import Foundation

struct PointerGestureRegion: Equatable {
    var bounds: CGRect
    var samples: [PointerSample]
    var startedAt: Double
    var endedAt: Double
}

struct DesktopFocusImage {
    let data: Data
    let region: CGRect
    let objectIndices: [Int]
    var dataURL: String { "data:image/jpeg;base64," + data.base64EncodedString() }
}

/// Dense movement stays bounded while completed objects survive long speech.
/// Closure detection is linear per accepted sample, not quadratic per frame.
struct PointerGestureSession {
    private(set) var samples: [PointerSample] = []
    private(set) var regions: [PointerGestureRegion] = []
    static let maximumSamples = 768
    static let maximumRegions = 8

    mutating func reset() { samples.removeAll(keepingCapacity: true); regions.removeAll(keepingCapacity: true) }
    mutating func append(_ sample: PointerSample) {
        guard sample.x.isFinite, sample.y.isFinite, sample.elapsed.isFinite else { return }
        if let previous = samples.last {
            guard sample.elapsed >= previous.elapsed else { return }
            if hypot(sample.x - previous.x, sample.y - previous.y) < 0.5 { return }
        }
        samples.append(sample)
        if samples.count > Self.maximumSamples { samples.removeFirst(samples.count - Self.maximumSamples) }
        let geometry = PointerGestureGeometry(points: samples.map { CGPoint(x: $0.x, y: $0.y) })
        guard let range = geometry.closedLoopEnding(at: samples.count - 1) else { return }
        let contour = Array(samples[range])
        guard let bounds = PointerGestureGeometry.boundingBox(contour.map { CGPoint(x: $0.x, y: $0.y) }) else { return }
        // A completed object's contour must not become the approach stroke
        // of another object. Otherwise the large combined bounding diagonal
        // relaxes closure tolerance and invents a bridge between two circles.
        // Reusing the old contour is valid only to refine that same object;
        // a genuinely new larger gesture starts after the completed frontier.
        if let frontier = regions.map(\.endedAt).max(),
           let start = contour.first?.elapsed, start <= frontier,
           !regions.contains(where: { Self.sameObject($0.bounds, bounds) }) {
            return
        }
        let region = PointerGestureRegion(bounds: bounds, samples: Self.compact(contour, maximum: 24),
            startedAt: contour.first?.elapsed ?? sample.elapsed, endedAt: sample.elapsed)
        if let index = regions.firstIndex(where: { Self.sameObject($0.bounds, bounds) }) {
            let start = regions[index].startedAt
            regions[index] = region
            regions[index].startedAt = start
        } else {
            regions.append(region)
            if regions.count > Self.maximumRegions { regions.removeFirst(regions.count - Self.maximumRegions) }
        }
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
        var length = CGFloat.zero
        for start in stride(from: endIndex - 1, through: 0, by: -1) {
            let first = points[start], next = points[start + 1]
            minX = min(minX, first.x); maxX = max(maxX, first.x)
            minY = min(minY, first.y); maxY = max(maxY, first.y)
            length += hypot(first.x - next.x, first.y - next.y)
            guard endIndex - start >= 5, maxX - minX >= 5, maxY - minY >= 5 else { continue }
            let diagonal = hypot(maxX - minX, maxY - minY)
            if hypot(first.x - end.x, first.y - end.y) <= max(5, diagonal * 0.30),
               length >= max(20, diagonal * 2.1) { return start...endIndex }
        }
        return nil
    }
}
