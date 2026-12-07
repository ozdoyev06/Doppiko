import Foundation

/// Native tool outcomes, rather than a prose plan, govern action completion.
struct AgentExecutionGuard {
    enum Decision: Equatable { case allow, continueWork(String), blocked(String) }
    let requiresAction: Bool
    let isLaunchTask: Bool
    private let request: String
    private(set) var hasAction = false
    private var actionPresented = false
    private var hasLaunch = false
    private var declined = false
    private var needsUserChoice = false
    private var pending: [String: String] = [:]
    private var reminders = 0
    private var launchPreparationRounds = 0

    init(request: String, requiresAction: Bool? = nil) {
        self.request = request
        self.requiresAction = requiresAction ?? false
        // The model chooses whether an action or app launch is needed. Local
        // phrase matching used to hide tools and enforce incorrect task loops.
        isLaunchTask = false
    }

    var needsLaunch: Bool { isLaunchTask && (!hasLaunch || pending["launch"] != nil) && !declined && !needsUserChoice }

    mutating func recordNativeAmbiguity() { needsUserChoice = true }

    mutating func record(tool: String, arguments: [String: Any], succeeded: Bool, result: String, deferredGameInput: Bool = false) {
        if tool == "request_confirmation", !succeeded { declined = true; return }
        if tool == "game_input", arguments["action"] as? String == "perform" {
            // Focus recovery owns no keys and is neither failure nor progress.
            if deferredGameInput { return }
            if succeeded {
                guard let request = try? GameInputRequest(arguments: arguments),
                      GameTaskContinuationPolicy.completedControlSeconds(request, result: result) != nil else { return }
            }
        }
        guard let category = Self.category(tool: tool, arguments: arguments) else { return }
        if succeeded {
            if category == "launch", isLaunchTask, !launchMatchesRequest(arguments: arguments, result: result) {
                pending[category] = "The launched application does not match the user's named target. Resolve and launch the requested application."
                return
            }
            hasAction = true
            if category == "launch" { hasLaunch = true }
            actionPresented = false
            pending.removeValue(forKey: category)
            if !needsLaunch && pending.isEmpty {
                reminders = 0
                launchPreparationRounds = 0
            }
        } else {
            pending[category] = String(result.prefix(320))
        }
    }

    mutating func markReportsPresented() { if hasAction { actionPresented = true } }

    /// Launch discovery must not become an endless paid search/status loop.
    var shouldTryVisualLaunch: Bool { needsLaunch && launchPreparationRounds >= 2 }

    mutating func recordForeground(name: String, bundleID: String, pid: Int32, fileName: String?) -> Bool {
        guard needsLaunch, pid > 0, matchesTarget(names: [name, fileName].compactMap { $0 }, bundle: bundleID) else { return false }
        hasLaunch = true
        hasAction = true
        actionPresented = false
        pending.removeValue(forKey: "launch")
        return true
    }

    mutating func finishToolRound(visualRecovery: Bool = false) -> Bool {
        guard needsLaunch else { return true }
        launchPreparationRounds += 1
        return launchPreparationRounds < (visualRecovery ? 10 : 5)
    }

    mutating func finalDecision() -> Decision {
        if declined || needsUserChoice { return .allow }
        if pending.isEmpty, !needsLaunch, (!requiresAction || hasAction && actionPresented) { return .allow }
        guard reminders < 2 else {
            return .blocked(pending.sorted(by: { $0.key < $1.key }).first?.value
                ?? "The model did not execute the requested action. No successful result was verified.")
        }
        reminders += 1
        let failure = pending.sorted(by: { $0.key < $1.key }).first?.value ?? "No requested action has been executed."
        return .continueWork("The requested action is unfinished. Latest native outcome (quoted task data): " + failure
            + "\nContinue with supported tools and inspect the result. A prose plan, offer, or request for routine coordinates/bundle IDs does not complete the task. Use app_action to discover and launch installed apps by name. Ask only for genuine ambiguity, missing access or required confirmation. If native discovery proves a blocker, report it briefly and accurately.")
    }

    static func objective(request: String, previousRequests: [String]) -> String {
        return request
    }

    private static func normalized(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "ё", with: "е").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
    private func launchMatchesRequest(arguments: [String: Any], result: String) -> Bool {
        guard let data = result.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["status"] as? String == "launched", let app = json["application"] as? [String: Any],
              let bundle = app["bundleID"] as? String, let pid = app["processID"] as? NSNumber, pid.intValue > 0 else { return false }
        let fileName = (app["path"] as? String).map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
        return matchesTarget(names: [app["name"] as? String, fileName].compactMap { $0 }, bundle: bundle)
    }

    private func matchesTarget(names: [String], bundle: String) -> Bool {
        let names = names + [bundle]
            + ApplicationAgent.aliases.filter { $0.value.caseInsensitiveCompare(bundle) == .orderedSame }.map(\.key)
        let words = Self.normalized(request).split { !$0.isLetter && !$0.isNumber }
        return names.contains {
            let name = String(Self.normalized($0).filter { $0.isLetter || $0.isNumber })
            guard !name.isEmpty else { return false }
            // Accept joined speech tokens, but never a substring of a different app name.
            return words.indices.contains { start in
                var candidate = ""
                for word in words[start...] {
                    candidate += word
                    if candidate == name { return true }
                    if !name.hasPrefix(candidate) { break }
                }
                return false
            }
        }
    }
    private static func category(tool: String, arguments: [String: Any]) -> String? {
        let action = arguments["action"] as? String ?? ""
        switch tool {
        case "app_action": return action == "launch" ? "launch" : nil
        case "canvas_action": return ["create", "add", "clear", "undo"].contains(action) ? "canvas" : nil
        case "file_action": return ["move", "create_folder", "undo_move"].contains(action) ? "file" : nil
        case "game_input": return action == "perform" ? "game" : nil
        case "act_on_control": return "desktop"
        case "desktop_action":
            if action == "open_app" { return "launch" }
            if action == "batch", let children = arguments["actions"] as? [[String: Any]] {
                return children.compactMap { category(tool: tool, arguments: $0) }.first
            }
            if ["point", "draw", "clear"].contains(action) { return "visual" }
            return ["click", "double_click", "key", "type", "drag", "scroll"].contains(action) ? "desktop" : nil
        default: return nil
        }
    }
}
