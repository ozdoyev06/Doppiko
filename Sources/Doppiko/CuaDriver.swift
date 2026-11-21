import Foundation
import Darwin
import CoreGraphics

/// One embedded Cua runtime per host. The child inherits the signed app's
/// Accessibility identity. Its private pipes carry only the tools we map below.
@MainActor
final class CuaDriver {
    typealias Object = [String: Any]
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var reader: DispatchSourceRead?
    private var buffer = Data()
    private var sequence = 0
    private var pending: [Int: CheckedContinuation<Object, Error>] = [:]
    private var startup: Task<Void, Error>?

    deinit {
        reader?.cancel()
        if let process {
            DesktopInputOrigin.trackDriver(process.processIdentifier, active: false)
            if process.isRunning { process.terminate() }
        }
    }

    private func start() throws {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/cua-driver")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw DesktopError.invalidAction("В сборке отсутствует Cua Driver. Переустановите Doppiko.")
        }
        let child = Process()
        let to = Pipe(), from = Pipe()
        child.executableURL = url
        child.arguments = ["mcp", "--direct", "--embedded"]
        child.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                             "CUA_DRIVER_EMBEDDED": "1", "CUA_DRIVER_HOST_BUNDLE_ID": Bundle.main.bundleIdentifier ?? "app.doppiko.desktop",
                             "CUA_DRIVER_WINDOW_CHANGE_TIMEOUT_MS": "120", "DO_NOT_TRACK": "1", "CUA_DRIVER_RS_TELEMETRY_ENABLED": "0"]
        child.standardInput = to
        child.standardOutput = from
        child.standardError = FileHandle.nullDevice
        try child.run()
        to.fileHandleForReading.closeFile()
        from.fileHandleForWriting.closeFile()
        let handle = from.fileHandleForReading
        let fd = handle.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        process = child
        DesktopInputOrigin.trackDriver(child.processIdentifier, active: true)
        input = to.fileHandleForWriting
        output = handle
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self, weak child] in
            MainActor.assumeIsolated {
                guard let self, let child, self.process === child else { return }
                self.receive(fd: fd)
            }
        }
        reader = source
        source.resume()
    }

    private func receive(fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: 32768)
        let n = Darwin.read(fd, &bytes, bytes.count)
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard n > 0 else { stop(reason: "Соединение с Cua Driver закрыто."); return }
        buffer.append(contentsOf: bytes.prefix(n))
        guard buffer.count <= 32 * 1024 * 1024 else { stop(reason: "Слишком большой ответ Cua Driver."); return }
        while let newline = buffer.firstIndex(of: 10) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let message = (try? JSONSerialization.jsonObject(with: line)) as? Object,
                  let id = message["id"] as? Int, let waiting = pending.removeValue(forKey: id) else { continue }
            if let result = message["result"] as? Object { waiting.resume(returning: result) }
            else {
                let error = message["error"] as? Object
                waiting.resume(throwing: DesktopError.invalidAction(error?["message"] as? String ?? "Cua Driver RPC error"))
            }
        }
    }

    func stop(reason: String = "Управление остановлено.") {
        startup?.cancel()
        startup = nil
        reader?.cancel()
        reader = nil
        input?.closeFile()
        input = nil
        output?.closeFile()
        output = nil
        if let process {
            DesktopInputOrigin.trackDriver(process.processIdentifier, active: false)
            if process.isRunning { process.terminate() }
        }
        process = nil
        buffer.removeAll()
        let active = pending.values
        pending.removeAll()
        for waiting in active { waiting.resume(throwing: DesktopError.invalidAction(reason)) }
    }

    private func send(_ message: Object) throws {
        guard let input, process?.isRunning == true else { throw DesktopError.invalidAction("Cua Driver отключён.") }
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(10)
        try input.write(contentsOf: data)
    }

    private func request(_ method: String, params: Object) async throws -> Object {
        try Task.checkCancellation()
        sequence += 1
        let id = sequence
        let timeout = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pending[id] != nil else { return }
                self.stop(reason: "Cua Driver не ответил. Проверьте экран перед следующим действием.")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                do { try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params]) }
                catch { pending.removeValue(forKey: id)?.resume(throwing: error) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.pending[id] != nil else { return }
                self.stop()
            }
        }
    }

    func connect() async throws {
        if let startup { try await startup.value; return }
        try start()
        let child = process
        let handshake = Task {
            _ = try await request("initialize", params: ["protocolVersion": "2024-11-05", "capabilities": Object(),
                                  "clientInfo": ["name": "Doppiko", "version": "0.14.0"]])
            try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
            // The host owns the visible cursor. Embedded MCP needs no overlay configuration.
        }
        startup = handshake
        do { try await handshake.value }
        catch { if process === child { stop() }; throw error }
    }

    enum Tool: String { case click, drag, scroll, permissions = "check_permissions", display = "get_screen_size",
                             pressKey = "press_key", hotkey, typeText = "type_text", move = "move_cursor" }

    /// The host already observed this display. Match Cua's uncapped desktop
    /// coordinate frame (platform-macos/get_screen_size.rs), without a second capture.
    static func pixel(_ point: CGPoint, bounds: CGRect) throws -> CGPoint {
        let id = CGMainDisplayID()
        guard bounds == CGDisplayBounds(id), bounds.contains(point),
              let mode = CGDisplayCopyDisplayMode(id), mode.width > 0, mode.pixelWidth > 0 else {
            throw DesktopError.invalidCoordinates
        }
        let scale = (2 * CGFloat(mode.pixelWidth) / CGFloat(mode.width)).rounded() / 2
        return CGPoint(x: (point.x - bounds.minX) * scale, y: (point.y - bounds.minY) * scale)
    }

    @discardableResult
    func call(_ tool: Tool, _ args: Object) async throws -> Object {
        try await connect()
        let result = try await request("tools/call", params: ["name": tool.rawValue, "arguments": args])
        let messages = (result["content"] as? [Object] ?? []).compactMap { $0["text"] as? String }
        if result["isError"] as? Bool == true {
            throw DesktopError.invalidAction("Cua Driver: " + String((messages.first ?? tool.rawValue).prefix(700)))
        }
        return result
    }
}
