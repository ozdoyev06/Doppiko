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
