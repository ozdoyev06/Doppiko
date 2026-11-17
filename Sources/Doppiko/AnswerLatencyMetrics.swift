import Foundation

/// Separate the time spent completing a task from synthesis and local playback.
/// Callers pass monotonic uptime so wall-clock adjustments cannot skew a stage.
/// A zero value means that stage has not completed, or completed immediately.
struct AnswerLatencyMetrics {
    private var operationStartedAt: TimeInterval?
    private var finalAnswerAt: TimeInterval?
    private var synthesisStartedAt: TimeInterval?
    private var firstPCMAt: TimeInterval?
    private var playbackStartedAt: TimeInterval?

    var finalAnswerSeconds: TimeInterval { interval(from: operationStartedAt, to: finalAnswerAt) }
    var synthesisFirstPCMSeconds: TimeInterval { interval(from: synthesisStartedAt, to: firstPCMAt) }
    var firstPCMToPlaybackSeconds: TimeInterval { interval(from: firstPCMAt, to: playbackStartedAt) }

    var diagnosticValues: [String: Double] {
        ["finalAnswerSeconds": finalAnswerSeconds,
         "synthesisFirstPCMSeconds": synthesisFirstPCMSeconds,
         "firstPCMToPlaybackSeconds": firstPCMToPlaybackSeconds]
    }

    mutating func beginOperation(at now: TimeInterval) {
        self = Self()
        if now.isFinite { operationStartedAt = now }
    }

    mutating func acceptFinalAnswer(at now: TimeInterval) {
        guard finalAnswerAt == nil, valid(now, after: operationStartedAt) else { return }
        finalAnswerAt = now
    }

    mutating func beginSynthesis(at now: TimeInterval) {
        guard synthesisStartedAt == nil, valid(now, after: operationStartedAt) else { return }
        synthesisStartedAt = now
    }

    mutating func receiveFirstPCM(at now: TimeInterval) {
        guard firstPCMAt == nil, valid(now, after: synthesisStartedAt) else { return }
        firstPCMAt = now
    }

    mutating func beginPlayback(at now: TimeInterval) {
        guard playbackStartedAt == nil, valid(now, after: firstPCMAt) else { return }
        playbackStartedAt = now
    }

    private func valid(_ now: TimeInterval, after start: TimeInterval?) -> Bool {
        guard let start else { return false }
        return now.isFinite && now >= start
    }

    private func interval(from start: TimeInterval?, to end: TimeInterval?) -> TimeInterval {
        guard let start, let end else { return 0 }
        return end - start
    }
}
