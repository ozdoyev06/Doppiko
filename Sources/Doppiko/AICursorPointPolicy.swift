import CoreGraphics
import Foundation

enum AICursorPointPolicy {
    static let indicationDuration: TimeInterval = 0.52
    static let dwellDuration: TimeInterval = 0.35
    static let resultDuration: TimeInterval = 2.4

    static func pose(elapsed: TimeInterval, reducedMotion: Bool) -> (scale: CGFloat, lean: CGFloat, animating: Bool) {
        guard !reducedMotion, elapsed.isFinite, elapsed >= 0, elapsed < indicationDuration else { return (1, 0, false) }
        let wave = sin(.pi * elapsed / indicationDuration)
        let pulse = CGFloat(wave * wave)
        return (1 + 0.045 * pulse, -0.025 * pulse, true)
    }
}

/// A stale timer must never dismiss a later point or a spoken reply.
struct AICursorPointResultLease {
    private(set) var deadline: TimeInterval?
    private var generation = UUID()

    mutating func retain(at now: TimeInterval, duration: TimeInterval = AICursorPointPolicy.resultDuration) -> UUID {
        generation = UUID()
        deadline = now + duration
        return generation
    }
    mutating func cancel() { generation = UUID(); deadline = nil }
    func isActive(at now: TimeInterval) -> Bool { deadline.map { now < $0 } ?? false }
    mutating func expire(_ token: UUID, at now: TimeInterval) -> Bool {
        guard token == generation, let deadline, now >= deadline else { return false }
        self.deadline = nil
        return true
    }
}
