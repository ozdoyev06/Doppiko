import Foundation

// Portable, testable tracking/filter mathematics (adapted from the Komek.AI
// Windows tracking.py CursorMotionModel/OneEuroFilter design).
struct FacePose: Equatable {
    let centerX: Double   // normalized image coordinate, 0...1
    let centerY: Double
    let yaw: Double       // calibrated horizontal signal; image-right is positive; positive points toward the raw image's right
    let pitch: Double     // radians; positive points upward in the raw image
    let area: Double

    var isValid: Bool {
        centerX.isFinite && centerY.isFinite && yaw.isFinite && pitch.isFinite && area.isFinite
        && (0...1).contains(centerX) && (0...1).contains(centerY)
        && (0.025...1).contains(area) && abs(yaw) <= .pi && abs(pitch) <= .pi
    }
}

struct CursorVector: Equatable {
    let x: Double // pixels / second; positive moves right
    let y: Double // pixels / second; positive moves down
    static let zero = CursorVector(x: 0, y: 0)
}

struct HeadControlConfiguration {
    var sensitivity: Double = 1.0
    var deadZone: Double = 0.035
    var smoothing: Double = 0.55
    var invertX = false
    var invertY = false
    var maxSpeed: Double = 1000
}

struct OneEuroAxis {
    private var filtered: Double?
    private var derivative = 0.0
    private var previousValue: Double?
    private var previousTime: Double?
    var minCutoff: Double = 0.8
    var beta: Double = 0.7
    var derivativeCutoff: Double = 1.0

    mutating func reset() {
        filtered = nil
        derivative = 0
        previousValue = nil
        previousTime = nil
    }

    private func alpha(_ cutoff: Double, dt: Double) -> Double {
        let timeConstant = 1.0 / (2.0 * Double.pi * max(0.02, cutoff))
        return 1.0 / (1.0 + timeConstant / dt)
    }

    mutating func update(_ input: Double, at time: Double) -> Double {
        guard input.isFinite, time.isFinite else { return filtered ?? 0 }
        let dt = min(0.2, max(1.0 / 120.0, time - (previousTime ?? (time - 1.0 / 20.0))))
        let rawDerivative = previousValue.map { (input - $0) / dt } ?? 0
        derivative += alpha(derivativeCutoff, dt: dt) * (rawDerivative - derivative)
        let adaptiveCutoff = minCutoff + beta * abs(derivative)
        let next = (filtered ?? input) + alpha(adaptiveCutoff, dt: dt) * (input - (filtered ?? input))
        filtered = next
        previousValue = input
        previousTime = time
        return next
    }
}

struct HeadMotionModel {
    private var neutral: FacePose?
    private var xFilter = OneEuroAxis()
    private var yFilter = OneEuroAxis()
    private var velocityX = 0.0
    private var velocityY = 0.0

    var isCalibrated: Bool { neutral != nil }

    mutating func calibrate(to pose: FacePose) {
        guard pose.isValid else { reset(); return }
        neutral = pose
        xFilter.reset()
        yFilter.reset()
        velocityX = 0
        velocityY = 0
    }

    mutating func reset() {
        neutral = nil
        xFilter.reset()
        yFilter.reset()
        velocityX = 0
        velocityY = 0
    }

    mutating func update(pose: FacePose, at time: Double, config: HeadControlConfiguration) -> CursorVector {
        guard let neutral, pose.isValid, time.isFinite,
              config.sensitivity.isFinite, config.deadZone.isFinite,
              config.smoothing.isFinite, config.maxSpeed.isFinite else { return .zero }
        let smoothing = min(1, max(0, config.smoothing))
        let deadZone = min(0.3, max(0.005, config.deadZone))
        let sensitivity = min(5, max(0.1, config.sensitivity))
        let speedLimit = min(2000, max(0, config.maxSpeed))
        xFilter.minCutoff = 1.8 - smoothing * 1.45
        yFilter.minCutoff = xFilter.minCutoff
        xFilter.beta = 0.9 - smoothing * 0.7
        yFilter.beta = xFilter.beta

        // A person facing an unmirrored camera moves toward image-right when
        // moving to their own left. Invert CONTROL X once; never mirror video.
        // Vision image Y is upward; Quartz cursor Y is downward.
        let rawX = -(pose.yaw - neutral.yaw) * 0.9 - (pose.centerX - neutral.centerX) * 1.3
        let rawY = -(pose.pitch - neutral.pitch) * 0.9 - (pose.centerY - neutral.centerY) * 1.3
        let dx = xFilter.update(rawX, at: time)
        let dy = yFilter.update(rawY, at: time)
        let distance = hypot(dx, dy)
        if distance <= deadZone {
            velocityX = 0
            velocityY = 0
            return .zero
        }

        let activeDistance = distance - deadZone
        let shapedSpeed = min(speedLimit, (activeDistance * 2_100 + activeDistance * activeDistance * 800) * sensitivity)
        let targetX = dx / distance * shapedSpeed * (config.invertX ? -1 : 1)
        let targetY = dy / distance * shapedSpeed * (config.invertY ? -1 : 1)
        // Output smoothing keeps small movements smooth without introducing drag.
        let blend = 0.95 - smoothing * 0.70
        velocityX += (targetX - velocityX) * blend
        velocityY += (targetY - velocityY) * blend
        guard velocityX.isFinite, velocityY.isFinite else { return .zero }
        return CursorVector(x: velocityX, y: velocityY)
    }
}

/// One coordinate contract for Vision, the unmirrored image and the preview.
/// Face-local landmarks become WHOLE-image normalized lower-left coordinates.
enum FaceImageGeometry {
    static func landmark(_ point: CGPoint, in bounds: CGRect) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite,
              (0...1).contains(point.x), (0...1).contains(point.y),
              bounds.minX.isFinite, bounds.minY.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let result = CGPoint(x: bounds.minX + point.x * bounds.width,
                             y: bounds.minY + point.y * bounds.height)
        guard (0...1).contains(result.x), (0...1).contains(result.y) else { return nil }
        return result
    }

    // Vision uses right-handed rotation: positive yaw is counterclockwise,
    // while positive pitch is a downward nod. FacePose uses image directions.
    static func horizontalSignal(_ nosePoints: [CGPoint]) -> Double? {
        guard !nosePoints.isEmpty, nosePoints.allSatisfy({ $0.x.isFinite && $0.y.isFinite
            && (0...1).contains($0.x) && (0...1).contains($0.y) }) else { return nil }
        let center = nosePoints.reduce(0.0) { $0 + Double($1.x) } / Double(nosePoints.count)
        return (center - 0.5) * 1.6
    }
    static func imagePitch(visionPitch: Double) -> Double { -visionPitch }
}

/// A missing/ambiguous frame never authorizes movement. Sustained loss or a
/// camera stall invalidates the baseline, even if a face returns before a timer.
struct HeadTrackingContinuity {
    enum Decision: Equatable { case valid, interrupted, resetRequired }
    private(set) var lastValidTime: TimeInterval?
    private(set) var failures = 0
    let maximumGap: TimeInterval = 0.8
    let maximumFailures = 4

    mutating func reset() { lastValidTime = nil; failures = 0 }

    mutating func observe(singleValidFace: Bool, at time: TimeInterval) -> Decision {
        guard time.isFinite else { reset(); return .resetRequired }
        let stale = lastValidTime.map { time < $0 || time - $0 > maximumGap } ?? false
        guard singleValidFace else {
            failures += 1
            return stale || failures >= maximumFailures ? .resetRequired : .interrupted
        }
        lastValidTime = time
        failures = 0
        return stale ? .resetRequired : .valid
    }
}

/// Quartz display coordinates can be negative and the union can contain gaps.
enum HeadScreenGeometry {
    static func clamp(_ proposed: CGPoint, current: CGPoint, displays: [CGRect]) -> CGPoint {
        guard proposed.x.isFinite, proposed.y.isFinite else { return current }
        let frames = displays.filter {
            $0.minX.isFinite && $0.minY.isFinite && $0.width.isFinite && $0.height.isFinite
                && $0.width > 2 && $0.height > 2
        }
        // With no usable display geometry, don't inject an unbounded event.
        guard !frames.isEmpty else { return current }
        if frames.contains(where: { $0.contains(proposed) }) { return proposed }
        let reference = frames.first(where: { $0.contains(current) }) ?? frames.min {
            distanceSquared(current, to: $0) < distanceSquared(current, to: $1)
        }!
        return CGPoint(x: min(max(proposed.x, reference.minX + 1), reference.maxX - 1),
                       y: min(max(proposed.y, reference.minY + 1), reference.maxY - 1))
    }

    private static func distanceSquared(_ p: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - p.x, 0, p.x - rect.maxX)
        let dy = max(rect.minY - p.y, 0, p.y - rect.maxY)
        return dx * dx + dy * dy
    }
}

struct NeutralCalibration {
    private(set) var samples = [FacePose]()
    let needed = 30

    var progress: Double { min(1, Double(samples.count) / Double(needed)) }

    mutating func reset() { samples.removeAll(keepingCapacity: true) }

    mutating func add(_ pose: FacePose) -> FacePose? {
        guard pose.isValid, pose.area >= 0.04 else {
            reset()
            return nil
        }
        samples.append(pose)
        if samples.count < needed { return nil }
        defer { reset() }
        let centersX = samples.map(\.centerX)
        let centersY = samples.map(\.centerY)
        let yaws = samples.map(\.yaw)
        let pitches = samples.map(\.pitch)
        // Reject calibration if user moved significantly during the baseline.
        let rangeX = (centersX.max() ?? 0) - (centersX.min() ?? 0)
        let rangeY = (centersY.max() ?? 0) - (centersY.min() ?? 0)
        let yawRange = (yaws.max() ?? 0) - (yaws.min() ?? 0)
        let pitchRange = (pitches.max() ?? 0) - (pitches.min() ?? 0)
        guard rangeX < 0.06, rangeY < 0.06, yawRange < 0.20, pitchRange < 0.20 else { return nil }
        func mean(_ xs: [Double]) -> Double { xs.reduce(0, +) / Double(xs.count) }
        return FacePose(centerX: mean(centersX), centerY: mean(centersY),
                        yaw: mean(yaws), pitch: mean(pitches), area: mean(samples.map(\.area)))
    }
}
