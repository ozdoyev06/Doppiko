import AppKit
import Darwin

/// A reference belongs to one observation in one user request. Only published refs
/// can be used, even if another process has created snapshots for the same app.
@MainActor
final class AgentDesktopSession {
    private let session = UUID().uuidString
    private var refs = Set<String>()
    private var owner: pid_t?
    private var window: Int?
    private let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agent-desktop")

    var installed: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    static let actions = ["click", "check", "uncheck", "expand", "collapse", "scroll-to"]
    static let tool: [String: Any] = [
        "type": "function", "name": "act_on_control",
        "description": "Operate a native control from the most recent read_ui using its qualified ref. A new observation follows. Use screenshots and computer for custom surfaces. Confirm consequential actions using request_confirmation.",
        "parameters": ["type": "object", "properties": [
            "action": ["type": "string", "enum": actions], "ref": ["type": "string"]
        ], "required": ["action", "ref"], "additionalProperties": false]
    ]

    func invalidate() {
        refs.removeAll()
        owner = nil
        window = nil
    }

    func observe(windowID: () -> Int?) async throws -> String {
        invalidate()
        guard let app = NSWorkspace.shared.frontmostApplication, let name = app.localizedName,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let id = windowID(), id > 0 else { throw DesktopError.invalidAction("No foreground window for semantic observation.") }
        let data = try await run(["snapshot", "--app", name, "--window-id", "w-\(id)", "--compact", "--max-depth", "12"])
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier, windowID() == id,
              let tree = data["tree"] as? [String: Any],
              (data["window"] as? [String: Any])?["id"] as? String == "w-\(id)" else {
            throw DesktopError.invalidAction("The observed window changed.")
        }
        var rows = [[String: String]]()
        var published = Set<String>()
        var clipped = false
        var bytes = 0
        func visit(_ node: [String: Any], parent: String) {
            guard rows.count < 120, bytes < 14000 else { clipped = true; return }
            let role = node["role"] as? String ?? ""
            let name = node["name"] as? String ?? ""
            guard !DesktopUIInspectionPolicy.omitSubtree(role: role, subrole: node["subrole"] as? String ?? "",
                protected: (node["states"] as? [String] ?? []).contains("protected"), title: name,
                description: node["description"] as? String ?? "", identifier: node["identifier"] as? String ?? "") else { return }
            var row = ["role": role]
            if !parent.isEmpty { row["parent"] = parent }
            if !name.isEmpty { row["name"] = DesktopUIInspectionPolicy.metadata(name, scalars: 120) }
            if let ref = node["ref_id"] as? String, ref.range(of: #"^@[a-zA-Z0-9_-]+:e[0-9]+$"#, options: .regularExpression) != nil {
                row["ref"] = ref
                published.insert(ref)
            }
            if let states = node["states"] as? [String] { row["states"] = states.joined(separator: ",") }
            let index = String(rows.count)
            rows.append(row)
            bytes += row.values.reduce(0) { $0 + $1.utf8.count } + 40
            for child in node["children"] as? [[String: Any]] ?? [] { visit(child, parent: index) }
        }
        visit(tree, parent: "")
        guard !published.isEmpty else { throw DesktopError.invalidAction("No addressable controls in this window.") }
        let report: [String: Any] = ["backend": "agent-desktop", "app": name, "windowID": id,
            "complete": !clipped && data["complete"] as? Bool == true, "controls": rows]
        let encoded = try JSONSerialization.data(withJSONObject: report)
        refs = published
        owner = app.processIdentifier
        window = id
        return String(decoding: encoded, as: UTF8.self)
    }

    func act(_ args: [String: Any], windowID: Int?) async throws -> String {
        guard let action = args["action"] as? String, Self.actions.contains(action),
              let ref = args["ref"] as? String, refs.contains(ref), let owner,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == owner,
              windowID == window else {
            invalidate()
            throw DesktopError.invalidAction("Control or foreground changed. Inspect a fresh read_ui observation.")
        }
        invalidate()
        _ = try await run([action, ref])
        return "Semantic action delivered. Verify the resulting window before claiming the objective."
    }

    private func run(_ arguments: [String]) async throws -> [String: Any] {
        let child = Process()
        let pipe = Pipe()
        child.executableURL = executable
        child.arguments = ["--session", session] + arguments
        child.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "TMPDIR": NSTemporaryDirectory()]
        child.standardOutput = pipe
        child.standardError = FileHandle.nullDevice
        child.standardInput = FileHandle.nullDevice
        let handle = pipe.fileHandleForReading
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw DesktopError.captureFailed }
        try Task.checkCancellation()
        try child.run()
        pipe.fileHandleForWriting.closeFile()
        defer {
            if child.isRunning { child.terminate() }
            handle.closeFile()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 9
        var output = Data()
        var bytes = [UInt8](repeating: 0, count: 32768)
        while true {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline, output.count <= 2_000_000 else {
                throw DesktopError.invalidAction("Semantic operation exceeded its deadline or output budget. Inspect the fresh state before retrying.")
            }
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 { output.append(contentsOf: bytes.prefix(count)); continue }
            if count == 0 { break }
            guard errno == EAGAIN || errno == EINTR else { throw DesktopError.captureFailed }
            try await Task.sleep(for: .milliseconds(15))
        }
        guard let envelope = try JSONSerialization.jsonObject(with: output) as? [String: Any],
              envelope["ok"] as? Bool == true, let data = envelope["data"] as? [String: Any] else {
            let envelope = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any]
            let error = envelope?["error"] as? [String: Any]
            let code = error?["code"] as? String ?? "UNAVAILABLE"
            let delivery = (error?["disposition"] as? [String: Any])?["delivery"] as? String ?? "unknown"
            throw DesktopError.invalidAction("agent-desktop \(code) (delivery: \(delivery)). Inspect the current state before choosing another action.")
        }
        return data
    }
}
