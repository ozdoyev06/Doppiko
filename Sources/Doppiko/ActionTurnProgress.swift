import Foundation

struct ActionTurnProgress {
    let objective: String
    private(set) var pending: Int?
    private(set) var blocker: String?
    private var sequence = 0
    private var actionError: String?
    private var attempts: [String: Int] = [:]
    private var stalled = 0
    private var checkpoints: [String] = []
    private var verifiedAttempts: Set<String> = []
    private var seenEffects: Set<String> = []

    init(objective: String) {
        self.objective = objective
    }

    enum Retry: Equatable { case proceed, changeStrategy, stop }

    mutating func attempt(_ signature: String) -> Retry {
        stalled += 1
        attempts[signature, default: 0] += 1
        if stalled >= 12 { return .stop }
        if isRepeated(signature) || stalled >= 6 { return .changeStrategy }
        return .proceed
    }

    func isRepeated(_ signature: String) -> Bool { attempts[signature, default: 0] >= 3 }

    mutating func recordAction() {
        sequence += 1
        pending = sequence
        actionError = nil
    }

    mutating func recordFailure(_ reason: String) {
        guard pending != nil else { return }
        actionError = reason
    }

    mutating func verify(id: Int, achieved: Bool, evidence: String, signature: String, sceneAdvanced: Bool = false) -> Bool {
        let detail = String(evidence.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400))
        guard pending == id, !detail.isEmpty, !achieved || actionError == nil else { return false }
        pending = nil
        if achieved {
            blocker = nil
            actionError = nil
            let newAction = verifiedAttempts.insert(signature).inserted
            let newEffect = seenEffects.insert(detail.lowercased()).inserted
            if newEffect && (newAction || sceneAdvanced) {
                checkpoints.append(detail)
                stalled = 0
            }
        } else {
            blocker = actionError ?? detail
        }
        return true
    }

    var currentObstacle: String? { actionError ?? blocker }

    var canConclude: Bool { pending == nil && blocker == nil }

    var context: String {
        var lines = ["Original objective: " + objective]
        let visible = checkpoints.count <= 24
            ? checkpoints
            : Array(checkpoints.prefix(6)) + Array(checkpoints.suffix(18))
        lines += visible.map { "Checked effect: " + $0 }
        if let pending { lines.append("Verify action receipt #\(pending) using its observable result.") }
        if let blocker { lines.append("Last unresolved obstacle: " + blocker) }
        return lines.joined(separator: "\n")
    }
}
