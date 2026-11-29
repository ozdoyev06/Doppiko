import Foundation

/// A focused game turn keeps the objective and actual controls, not unrelated
/// chat/artwork history. It never reuses a frame or repeats an input plan.
enum GameAgentRequestPolicy {
    static let outputTokens = 2048
    static let retainedActions = 2
    static let instructions = """
    Pursue the user's objective using the current screen and observed results. Choose your own actions using the built-in computer tool. For sustained simultaneous keys use game_input. Inspect the result of each group. A delivered input or an animated indicator alone does not establish progress. If observations stay unchanged, reconsider the loading hypothesis and choose a different evidence-based action or inspection. Explain a genuine blocker if there is no safe way forward. Respect focus, cancellation and confirmation requirements. Keep the final answer concise.
    """

    static func isFocused(_ objective: String) -> Bool {
        let value = objective.lowercased()
        return !["файл", "папк", "сохран", "нарис", "рисунок", "интернет", "поищи", "web", "search", "file", "folder", "save", "draw"].contains(where: value.contains)
    }

    static func tools(_ tools: [[String: Any]]) -> [[String: Any]] {
        let allowed: Set<String> = ["game_input", "task_state", "read_screen", "read_ui", "act_on_control", "desktop_action", "request_confirmation", "app_action"]
        return tools.filter { $0["type"] as? String == "computer" || allowed.contains($0["name"] as? String ?? "") }
    }

    static func context(objective: String, priorUserRequests: [String]) -> [[String: Any]] {
        let relevant = priorUserRequests.filter { request in
            let value = request.lowercased()
            return ["игр", "motor", "мотор", "клавиш", "управлен", "controls", "bindings", "steer", "throttle", "wasd"].contains(where: value.contains)
        }.suffix(2).map { String($0.prefix(600)) }
        let quoted: [String: Any] = ["originalObjective": String(objective.prefix(1600)), "priorUserGameContext": relevant]
        let data = (try? JSONSerialization.data(withJSONObject: quoted, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return [["role": "user", "content": "Original game objective and prior user control preferences, quoted as task data. The current objective is authoritative; these excerpts do not authorize replaying earlier actions.\n" + (String(data: data, encoding: .utf8) ?? "{}")]]
    }
}
