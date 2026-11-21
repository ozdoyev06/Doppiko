import Foundation

/// App allowances, not provider/model limits. Reasoning also consumes
/// max_output_tokens: https://developers.openai.com/api/docs/guides/reasoning#allocating-space-for-reasoning
enum AIOutputRecoveryPolicy {
    static let maximumOutputTokens = 32_768
    static let maximumRecoveryAttempts = 1

    static func outputLimit(reasoningEffort: String, requested: Int?) -> Int {
        min(maximumOutputTokens, max(256, requested ?? (reasoningEffort == "none" ? 800 : 1600)))
    }

    static func recoveryLimit(response: [String: Any], tools: [[String: Any]],
                              currentLimit: Int, recoveryAttempts: Int) -> Int? {
        guard recoveryAttempts >= 0, recoveryAttempts < maximumRecoveryAttempts,
              response["status"] as? String == "incomplete",
              (response["incomplete_details"] as? [String: Any])?["reason"] as? String == "max_output_tokens",
              tools.allSatisfy({ $0["type"] as? String == "function" }),
              let output = response["output"] as? [[String: Any]],
              output.allSatisfy({ ["message", "reasoning", "function_call"].contains($0["type"] as? String ?? "") }) else {
            return nil
        }
        let bounded = outputLimit(reasoningEffort: "none", requested: currentLimit)
        return min(maximumOutputTokens, max(8192, bounded * 2))
    }

    static let retryInstructions = """
    The previous response reached its output-token allowance and was discarded atomically. None of its function calls were executed. Produce a complete response under the new allowance. For a long tool operation, emit a smaller complete tool batch now and continue in later rounds, preserving the overall task and requested quality. Keep prose concise and every JSON argument complete. Do not claim that unfinished work is complete.
    """
}

/// These labels are the only details from a rejected command stored in diagnostics.
enum AICommandIssue: String, CaseIterable {
    case identity, functionArguments, computerEnvelope, computerArguments, unsupportedInput, screenCoordinates, mixedCalls, unavailableTool

    var correction: String {
        switch self {
        case .identity: return "Give each call a unique, nonempty call_id and use the offered tool name."
        case .functionArguments: return "Use one complete JSON object matching the function schema."
        case .computerEnvelope: return "Use one completed computer_call with 1–8 ordered actions."
        case .computerArguments: return "Use complete action fields; coordinates must be integer screenshot pixels. Use separate modifier and key names."
        case .unsupportedInput: return "Choose a supported Mac action or keyboard shortcut. Use type for literal text."
        case .screenCoordinates: return "Locate the target inside the latest full screenshot. If it is missing, inspect the screen."
        case .mixedCalls: return "Send either one computer_call or a local function call in this turn. Do not combine them."
        case .unavailableTool: return "Choose only from tools offered for this step."
        }
    }

    static let exhausted = (ru: " Автоматическая повторная попытка исчерпана. Уже выполненные шаги сохранены.",
                            en: " Automatic correction was unsuccessful. Previously completed steps were preserved.")

    var message: (ru: String, en: String) {
        switch self {
        case .identity: return ("В ответе OpenAI отсутствует имя или уникальный идентификатор команды.", "The OpenAI reply is missing a tool name or a unique call ID.")
        case .functionArguments: return ("OpenAI прислал повреждённые параметры команды.", "OpenAI returned malformed command parameters.")
        case .computerEnvelope: return ("OpenAI прислал неоднозначную или неподдерживаемую группу действий.", "OpenAI returned an ambiguous or unsupported group of desktop actions.")
        case .computerArguments: return ("Для действия на Mac пришли недопустимые параметры.", "The Mac action has invalid parameters.")
        case .unsupportedInput: return ("Для этого шага OpenAI выбрал неподдерживаемое действие или клавишу.", "OpenAI selected an unsupported action or key for this step.")
        case .screenCoordinates: return ("Указанная точка находится за пределами текущего снимка экрана.", "The requested point is outside the current screenshot.")
        case .mixedCalls: return ("OpenAI объединил несовместимые команды в одном шаге.", "OpenAI combined incompatible commands in one step.")
        case .unavailableTool: return ("OpenAI выбрал инструмент, недоступный для этого шага.", "OpenAI selected a tool unavailable for this step.")
        }
    }

    /// Replan only a fully received response consisting of unexecuted local proposals.
    /// A refusal, pending approval or server-side operation must never be replayed or bypassed.
    static func repairTools(response: [String: Any], offered: [[String: Any]]) -> [[String: Any]]? {
        guard response["status"] as? String == "completed", let items = response["output"] as? [[String: Any]],
              items.contains(where: { ["function_call", "computer_call"].contains($0["type"] as? String ?? "") }) else { return nil }
        for item in items {
            switch item["type"] as? String {
            case "reasoning": break
            case "message":
                if (item["content"] as? [[String: Any]])?.contains(where: { $0["type"] as? String == "refusal" }) == true { return nil }
            case "function_call":
                if item["name"] as? String == "request_confirmation" { return nil }
            case "computer_call":
                if let checks = item["pending_safety_checks"] {
                    guard let checks = checks as? [Any], checks.isEmpty else { return nil }
                }
            default: return nil
            }
            if let status = item["status"] as? String, status != "completed" { return nil }
        }
        let tools = offered.filter { ["function", "computer"].contains($0["type"] as? String ?? "") }
        return tools.isEmpty ? nil : tools
    }
}
