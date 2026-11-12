import Foundation

/// Unrelated obstacles do not exhaust a task's lifetime. Repeating the same
/// failed action without progress does stop, rather than wasting API credit.
struct ToolRecoveryPolicy {
    private var failures: [String] = []
    var failureCount: Int { failures.count }
    mutating func succeeded() { failures.removeAll(keepingCapacity: true) }
    mutating func failed(tool: String, arguments: [String: Any]) -> Bool {
        let data = (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])) ?? Data()
        let key = tool + ":" + (String(data: data, encoding: .utf8) ?? "invalid")
        failures.append(key)
        return failures.count <= 8 && failures.filter { $0 == key }.count < 3
    }
}
