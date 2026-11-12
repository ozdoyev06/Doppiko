import Foundation

/// Pure launcher policy. The helper may open the GUI; only the GUI may observe
/// the still-held hardware chord and begin recording. No key press is replayed.
/// This same source is compiled into the GUI and the small launch helper.
struct HotkeyLaunchPolicy {
    private var wasHeld = false
    private var blockedUntil: TimeInterval = -.infinity
    private var attemptSequence: UInt64 = 0
    private(set) var activeAttemptID: UInt64?
    let failureCooldown: TimeInterval
    let startupGrace: TimeInterval

    init(failureCooldown: TimeInterval = 3, startupGrace: TimeInterval = 5) {
        self.failureCooldown = failureCooldown.isFinite ? max(0, failureCooldown) : 3
        self.startupGrace = startupGrace.isFinite ? max(0, startupGrace) : 5
    }

    /// Changing preferences consumes any currently held gesture. A new choice
    /// must never turn keys already down into a fresh launch or a recording.
    mutating func resetAfterChordChange(chordHeld: Bool) {
        wasHeld = chordHeld
        activeAttemptID = nil
        blockedUntil = -.infinity
    }

    /// `now` is monotonic uptime. Suppressed samples still consume their edge:
    /// unlocking, a main-process exit, or a cooldown expiry while held must
    /// never turn an old chord into a new launch request.
    mutating func shouldLaunch(chordHeld: Bool, mainRunning: Bool, sessionLocked: Bool,
                               now: TimeInterval) -> Bool {
        let freshPress = chordHeld && !wasHeld
        wasHeld = chordHeld
        if mainRunning {
            blockedUntil = -.infinity
            activeAttemptID = nil
        }
        guard freshPress, !mainRunning, !sessionLocked, now.isFinite, now >= 0,
              now >= blockedUntil else { return false }
        blockedUntil = now + startupGrace
        attemptSequence &+= 1
        activeAttemptID = attemptSequence
        return true
    }

    /// Capture activeAttemptID when opening asynchronously and return it here.
    /// A late callback from an expired attempt cannot alter a newer attempt.
    mutating func recordLaunchResult(succeeded: Bool, now: TimeInterval, attemptID: UInt64? = nil) {
        guard let activeAttemptID, attemptID == nil || attemptID == activeAttemptID,
              now.isFinite, now >= 0 else { return }
        self.activeAttemptID = nil
        if !succeeded { blockedUntil = now + failureCooldown }
    }
}
