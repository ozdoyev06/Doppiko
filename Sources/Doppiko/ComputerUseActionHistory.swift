import CryptoKit
import CoreGraphics
import Foundation

/// Keeps a compact, ordered account of computer actions while the Responses
/// API is stateless. Raw typed text is deliberately never copied into it.
struct ComputerUseActionHistory {
    private(set) var entries: [String] = []
    private var clickAttempts: [ClickAttempt] = []
    private var blockedRetries: [String: Int] = [:]
    private var nextSequence = 0

    private struct ClickAttempt {
        let signature: String
        let target: DesktopUITargetObservation?
        let screenDigest: Data
        let hadNoEffect: Bool
    }

    struct RepeatMatch {
        let signature: String
        let targetLabel: String
        let attempts: Int
        let reason: String
    }

    var promptContext: String? {
        guard !entries.isEmpty else { return nil }
        return "Cumulative computer-action history for this request. These are ordered actions and driver observations, not proof the user's goal is complete. The current screenshot and accessibility map are authoritative. Do not discard earlier progress when choosing the next step.\n" + entries.joined(separator: "\n")
    }

    mutating func record(call: ComputerUseCall, driverResult: String,
                         beforeFrame: DesktopSnapshot?, beforeAccessibility: String?,
                         afterFrame: DesktopSnapshot?, afterAccessibility: String?) {
        let beforeDigest = digest(beforeFrame)
        let afterDigest = digest(afterFrame)
        for action in call.nativeActions where ["click", "double_click"].contains(action["action"] as? String ?? "") {
            let beforeTarget = target(for: action, accessibility: beforeAccessibility)
            let afterTarget = target(for: action, accessibility: afterAccessibility)
            let signature = clickSignature(action: action, target: beforeTarget)
            let targetStayed = beforeTarget?.identity == afterTarget?.identity
            let meaningfulAXState = beforeTarget?.hasMeaningfulState == true
            let stateStayed = beforeTarget?.state == afterTarget?.state
            let screenStayed = beforeDigest != nil && beforeDigest == afterDigest
            let noEffect = targetStayed && stateStayed && (meaningfulAXState || screenStayed)
            clickAttempts.append(.init(signature: signature, target: afterTarget ?? beforeTarget,
                                       screenDigest: afterDigest ?? beforeDigest ?? Data(), hadNoEffect: noEffect))
        }
        clickAttempts = Array(clickAttempts.suffix(64))

        nextSequence += 1
        let sequence = nextSequence
        let actionText = semanticActionSummary(call.nativeActions, beforeAccessibility: beforeAccessibility,
                                               afterAccessibility: afterAccessibility)
        let stateText = DesktopUIInspectionPolicy.stateChangeSummary(from: beforeAccessibility, to: afterAccessibility)
        append("\(sequence). \(actionText) — driver: \(driverResult) — post-action UI: \(stateText)")
    }

    mutating func recordSuppressed(_ match: RepeatMatch) -> Int {
        let count = (blockedRetries[match.signature] ?? 0) + 1
        blockedRetries[match.signature] = count
        nextSequence += 1
        append("\(nextSequence). Repeated action not sent: \(match.reason)")
        return count
    }

    func repeatMatch(for call: ComputerUseCall, frame: DesktopSnapshot?, accessibility: String?) -> RepeatMatch? {
        let actions = call.nativeActions
        guard !actions.isEmpty,
              actions.allSatisfy({ ["click", "double_click"].contains($0["action"] as? String ?? "") }) else { return nil }
        let currentDigest = digest(frame) ?? Data()
        var matched: [RepeatMatch] = []
        for action in actions {
            let currentTarget = target(for: action, accessibility: accessibility)
            let signature = clickSignature(action: action, target: currentTarget)
            let sameNoEffect = clickAttempts.filter {
                $0.signature == signature && $0.hadNoEffect
                    && (currentTarget?.hasMeaningfulState == true || $0.screenDigest == currentDigest)
                    && $0.target?.identity == currentTarget?.identity && $0.target?.state == currentTarget?.state
            }
            guard sameNoEffect.count >= 2 else { return nil }
            let label = currentTarget?.label ?? Self.coordinateLabel(action)
            let evidence = currentTarget?.hasMeaningfulState == true
                ? "its native state stayed the same after the previous click"
                : "the target and screenshot stayed the same after the previous click"
            matched.append(.init(signature: signature, targetLabel: label, attempts: sameNoEffect.count,
                                 reason: "\(label): \(evidence)"))
        }
        guard let first = matched.first else { return nil }
        return .init(signature: matched.map(\.signature).joined(separator: "|"),
                     targetLabel: matched.map(\.targetLabel).joined(separator: ", "),
                     attempts: matched.map(\.attempts).min() ?? first.attempts,
                     reason: matched.map(\.reason).joined(separator: "; "))
    }

    private mutating func append(_ value: String) {
        let safe = ConversationMemory.sanitized(String(value.prefix(720)))
        entries.append(safe)
        if entries.count > 32 { entries.removeFirst(entries.count - 32) }
    }

    private func target(for action: [String: Any], accessibility: String?) -> DesktopUITargetObservation? {
        guard let x = (action["x"] as? NSNumber)?.doubleValue,
              let y = (action["y"] as? NSNumber)?.doubleValue else { return nil }
        return DesktopUIInspectionPolicy.targetObservation(at: CGPoint(x: x, y: y), from: accessibility)
    }

    private func clickSignature(action: [String: Any], target: DesktopUITargetObservation?) -> String {
        // Different pixels, click counts, or mouse buttons still target the
        // same accessible control. Without AX, only exact repeated points match.
        if let target { return target.identity }
        return Self.coordinateLabel(action)
    }

    private func digest(_ frame: DesktopSnapshot?) -> Data? {
        guard let frame else { return nil }
        return Data(SHA256.hash(data: frame.jpegData))
    }

    private static func coordinateLabel(_ action: [String: Any]) -> String {
        let x = (action["x"] as? NSNumber)?.stringValue ?? "?"
        let y = (action["y"] as? NSNumber)?.stringValue ?? "?"
        return "screen point (\(x), \(y))"
    }

    private static func actionSummary(_ actions: [[String: Any]]) -> String {
        actions.prefix(8).map { action in
            let type = action["action"] as? String ?? "action"
            let x = (action["x"] as? NSNumber)?.stringValue
            let y = (action["y"] as? NSNumber)?.stringValue
            switch type {
            case "click", "double_click":
                return "\(type == "double_click" ? "Double-click" : "Click") \(action["button"] as? String ?? "left") at \(x ?? "?"),\(y ?? "?")"
            case "move": return "Move pointer to \(x ?? "?"),\(y ?? "?")"
            case "scroll": return "Scroll at \(x ?? "?"),\(y ?? "?") by \((action["delta_x"] as? NSNumber)?.stringValue ?? "0"),\((action["delta_y"] as? NSNumber)?.stringValue ?? "0")"
            case "key": return "Press keys \((action["keys"] as? [String] ?? []).joined(separator: "+"))"
            case "type": return "Type into the focused control (text omitted from action history)"
            case "drag":
                let path = action["path"] as? [[String: Any]] ?? []
                let first = path.first, last = path.last
                return "Drag from \((first?["x"] as? NSNumber)?.stringValue ?? "?"),\((first?["y"] as? NSNumber)?.stringValue ?? "?") to \((last?["x"] as? NSNumber)?.stringValue ?? "?"),\((last?["y"] as? NSNumber)?.stringValue ?? "?")"
            default: return type
            }
        }.joined(separator: "; ")
    }

    private func semanticActionSummary(_ actions: [[String: Any]], beforeAccessibility: String?,
                                       afterAccessibility: String?) -> String {
        actions.prefix(8).map { action in
            let type = action["action"] as? String ?? "action"
            if ["click", "double_click"].contains(type) {
                let before = target(for: action, accessibility: beforeAccessibility)
                let after = target(for: action, accessibility: afterAccessibility)
                let button = action["button"] as? String ?? "left"
                return "\(type == "double_click" ? "Double-click" : "Click") \(button) at \(Self.coordinateLabel(action)): " +
                    "target before: \(before?.summary ?? "no accessible control matched"); " +
                    "target after: \(after?.summary ?? "no accessible control matched")"
            }
            if ["key", "type"].contains(type),
               let focused = DesktopUIInspectionPolicy.focusedTargetObservation(from: beforeAccessibility) {
                return Self.actionSummary([action]) + " in focused control: \(focused.summary)"
            }
            return Self.actionSummary([action])
        }.joined(separator: "; ")
    }
}
