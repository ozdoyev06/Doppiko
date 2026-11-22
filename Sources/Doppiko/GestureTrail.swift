import CoreGraphics
import Foundation

struct GestureTrailSample: Equatable {
    let point: CGPoint
    let time: TimeInterval
}

struct GestureTrailCurve: Equatable {
    let start: CGPoint
    let control: CGPoint
    let end: CGPoint
}

struct GestureTrailChunk: Equatable {
    let id: Int64
    let born: TimeInterval
    let curves: [GestureTrailCurve]
}

/// Visual history only. The desktop driver's original samples remain the
/// authoritative geometry supplied to the model, independently of this fade.
struct GestureTrail {
    static let linger: TimeInterval = 0.75
    static let fadeDuration: TimeInterval = 3.75
    static let lifetime: TimeInterval = linger + fadeDuration
    static let chunkDuration: TimeInterval = 0.1
    static let maximumSamples = 360

    private(set) var samples: [GestureTrailSample] = []
    private var precedingSample: GestureTrailSample?
    private var lastAcceptedPoint: CGPoint?
    private var lastObservedTime: TimeInterval?

    init() { }

    /// Returns whether a new position was retained. An idle poll advances the
    /// clock but never refreshes the age of ink already under the pointer.
    @discardableResult
    mutating func append(point: CGPoint, at time: TimeInterval) -> Bool {
        guard point.x.isFinite, point.y.isFinite, Self.chunkID(at: time) != nil,
              lastObservedTime.map({ time >= $0 }) ?? true else { return false }
        prune(at: time)
        if let previous = lastAcceptedPoint,
           hypot(point.x - previous.x, point.y - previous.y) < 0.65 { return false }
        samples.append(GestureTrailSample(point: point, time: time))
        lastAcceptedPoint = point
        if samples.count > Self.maximumSamples {
            let removed = samples.count - Self.maximumSamples
            precedingSample = samples[removed - 1]
            samples.removeFirst(removed)
        }
        return true
    }

    mutating func prune(at time: TimeInterval) {
        guard time.isFinite, lastObservedTime.map({ time >= $0 }) ?? true else { return }
        lastObservedTime = time
        guard let firstLive = samples.firstIndex(where: { time - $0.time < Self.lifetime }) else {
            samples.removeAll(keepingCapacity: true)
            precedingSample = nil
            return
        }
        if firstLive > 0 {
            // Retain one private anchor so pruning does not reshape a newer
            // segment that is still fading. Its own expired ink is omitted.
            precedingSample = samples[firstLive - 1]
            samples.removeFirst(firstLive)
        }
    }

    mutating func clear() {
        samples.removeAll(keepingCapacity: true)
        precedingSample = nil
        lastAcceptedPoint = nil
        lastObservedTime = nil
    }

    func chunks(at time: TimeInterval) -> [GestureTrailChunk] {
        guard time.isFinite else { return [] }
        let available = samples.prefix { $0.time <= time }
        guard let firstLive = available.firstIndex(where: { time - $0.time < Self.lifetime }) else { return [] }
        var visible = Array(available[firstLive...])
        if firstLive > available.startIndex {
            visible.insert(available[available.index(before: firstLive)], at: 0)
        } else if let precedingSample, precedingSample.time <= time {
            visible.insert(precedingSample, at: 0)
        }
        guard visible.count >= 2 else { return [] }

        var groups: [(id: Int64, curves: [GestureTrailCurve])] = []
        func add(_ curve: GestureTrailCurve, bornAt timestamp: TimeInterval) {
            guard let id = Self.chunkID(at: timestamp),
                  Self.opacity(age: time - Double(id) * Self.chunkDuration) > 0 else { return }
            if groups.last?.id == id { groups[groups.count - 1].curves.append(curve) }
            else { groups.append((id, [curve])) }
        }

        // Straight end pieces keep the exact first and current pointer
        // positions. Interior quadratics stay inside each control triangle;
        // a sharp corner cannot cause a spline to overshoot a small target.
        func drawRun(_ visible: ArraySlice<GestureTrailSample>) {
            let visible = Array(visible)
            guard visible.count >= 2 else { return }
            let firstMid = Self.midpoint(visible[0].point, visible[1].point)
            add(GestureTrailCurve(start: visible[0].point,
                                  control: Self.midpoint(visible[0].point, firstMid), end: firstMid),
                bornAt: visible[0].time)
            if visible.count > 2 {
                for index in 1..<(visible.count - 1) {
                    add(GestureTrailCurve(start: Self.midpoint(visible[index - 1].point, visible[index].point),
                                          control: visible[index].point,
                                          end: Self.midpoint(visible[index].point, visible[index + 1].point)),
                        bornAt: visible[index].time)
                }
            }
            let last = visible.count - 1
            let finalMid = Self.midpoint(visible[last - 1].point, visible[last].point)
            add(GestureTrailCurve(start: finalMid,
                                  control: Self.midpoint(finalMid, visible[last].point), end: visible[last].point),
                bornAt: visible[last].time)
        }
        var start = 0
        for index in 1..<visible.count {
            let previous = visible[index-1], next = visible[index]
            let distance = hypot(next.point.x-previous.point.x,next.point.y-previous.point.y)
            if distance > 160 || (next.time-previous.time > 0.22 && distance > 48) {
                drawRun(visible[start..<index])
                start = index
            }
        }
        drawRun(visible[start...])
        return groups.map {
            GestureTrailChunk(id: $0.id, born: Double($0.id) * Self.chunkDuration, curves: $0.curves)
        }
    }

    static func opacity(age: TimeInterval) -> Double {
        guard age.isFinite else { return 0 }
        if age <= linger { return 1 }
        if age >= lifetime { return 0 }
        let progress = (age - linger) / fadeDuration
        return 1 - progress * progress * (3 - 2 * progress)
    }

    private static func chunkID(at time: TimeInterval) -> Int64? {
        guard time.isFinite else { return nil }
        return Int64(exactly: (time / chunkDuration).rounded(.down))
    }

    private static func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
        CGPoint(x: a.x * 0.5 + b.x * 0.5, y: a.y * 0.5 + b.y * 0.5)
    }
}
