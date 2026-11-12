import Foundation

/// Recover microphone interruptions, without an endless restart loop or
/// retrying missing permissions/assets. A quiet healthy minute resets a burst.
struct WakeRecoveryPolicy {
    private(set) var attempts = 0
    private var lastFailure: TimeInterval?
    mutating func reset() { attempts = 0; lastFailure = nil }
    mutating func nextDelay(retryable: Bool, now: TimeInterval) -> TimeInterval? {
        guard retryable, now.isFinite else { return nil }
        if let lastFailure, now - lastFailure > 60 { attempts = 0 }
        lastFailure = now
        let delays: [TimeInterval] = [0.6, 1.5, 4]
        guard attempts < delays.count else { return nil }
        defer { attempts += 1 }
        return delays[attempts]
    }
}
