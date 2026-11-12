import AppKit
import CoreGraphics
import Darwin
import Foundation

@MainActor
enum KomekLifecycle {
    /// Must run before constructing the SwiftUI App or a capture engine.
    static func handleCommandLine() -> Bool {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let handlesPermissions = arguments.contains("--permissions-check") || arguments.contains("--cursor-check")
        let handlesRelaunch = arguments.contains("--relaunch")
        guard handlesPermissions || handlesRelaunch else { return false }
        guard arguments.count == 2, handlesPermissions != handlesRelaunch else {
            fail("Expected --permissions-check OUTPUT_DIRECTORY or --relaunch PARENT_PID.", code: 64)
        }

        if arguments[0] == "--permissions-check" || arguments[0] == "--cursor-check" {
            guard !arguments[1].isEmpty, !arguments[1].hasPrefix("--") else {
                fail("A diagnostic output directory is required.", code: 64)
            }
            do {
                let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let state = KomekPermissionState.current()
                var report: [String: Any] = [
                    "cameraAuthorized": state.cameraAuthorized,
                    "accessibilityTrusted": state.accessibilityTrusted,
                    "canPostEvents": state.canPostEvents,
                    "cursorAuthorized": state.cursorAuthorized,
                    "ready": state.ready,
                    "bundlePath": Bundle.main.bundleURL.path,
                    "bundleIdentifier": Bundle.main.bundleIdentifier ?? "",
                    "cameraStarted": false,
                    "cursorEvents": false,
                    "networkUsed": false
                ]
                let checkCursor = arguments[0] == "--cursor-check"
                if checkCursor { report.merge(checkCursorMovement()) { _, new in new } }
                let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                let temporary = directory.appendingPathComponent(".permissions-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                                      attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let destination = directory.appendingPathComponent(checkCursor ? "cursor-check.json" : "permissions.json")
                guard Darwin.rename(temporary.path, destination.path) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                return true
            } catch {
                fail("Unable to write permission diagnostics: \(error.localizedDescription)", code: 1)
            }
        }

        guard arguments[0] == "--relaunch", let parent = pid_t(arguments[1]),
              parent > 1, getppid() == parent else {
            fail("The relaunch helper must be spawned by the specified parent process.", code: 64)
        }
        // Let relaunch() know validation finished before its parent exits.
        FileHandle.standardOutput.write(Data("KOMEK_RELAUNCH_READY\n".utf8))
        // Only our actual spawning parent is observed. No arbitrary process is
        // signalled, terminated, or waited on, and tracking is never enabled.
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while getppid() == parent {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                fail("The parent application did not exit before the relaunch deadline.", code: 1)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        do {
            let opener = Process()
            opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            opener.arguments = ["-n", Bundle.main.bundleURL.path]
            try opener.run()
            opener.waitUntilExit()
            guard opener.terminationReason == .exit, opener.terminationStatus == 0 else {
                fail("Unable to reopen Komek.AI.", code: 1)
            }
            return true
        } catch {
            fail("Unable to reopen Komek.AI: \(error.localizedDescription)", code: 1)
        }
    }

    /// Explicit diagnostic only: move four pixels, verify delivery, then restore
    /// only if the user has not moved away. Never clicks or starts tracking.
    private static func checkCursorMovement() -> [String: Any] {
        var result: [String: Any] = ["passed": false, "cursorEvents": false, "clickEvents": false]
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard session?["CGSSessionScreenIsLocked"] as? Bool != true,
              CGPreflightPostEventAccess(), let original = CGEvent(source: nil)?.location else { return result }
        let driver = SystemCursor()
        let forward = CursorVector(x: 40, y: 0)
        guard var target = driver.move(forward, elapsed: 0.1) else { return result }
        if hypot(target.x - original.x, target.y - original.y) < 1 {
            guard let alternative = driver.move(CursorVector(x: -40, y: 0), elapsed: 0.1) else { return result }
            target = alternative
        }
        result["cursorEvents"] = true
        Thread.sleep(forTimeInterval: 0.15)
        guard let observed = CGEvent(source: nil)?.location else { return result }
        let moved = hypot(target.x - original.x, target.y - original.y) >= 1
            && hypot(observed.x - target.x, observed.y - target.y) < 1
        result["movementVerified"] = moved
        // Never fight a physical movement or another controller.
        guard moved else { result["interferenceOrBlocked"] = true; return result }
        _ = driver.move(CursorVector(x: Double(original.x - observed.x) / 0.1,
                                     y: Double(original.y - observed.y) / 0.1), elapsed: 0.1)
        Thread.sleep(forTimeInterval: 0.1)
        let restored = CGEvent(source: nil).map { hypot($0.location.x - original.x, $0.location.y - original.y) < 1 } ?? false
        result["restored"] = restored
        result["passed"] = restored
        return result
    }

    /// The new application opens idle. Permissions becoming available never
    /// restart the camera or restore previously active cursor movement.
    static func relaunch() throws {
        guard let executable = Bundle.main.executableURL else {
            throw CocoaError(.executableNotLoadable)
        }
        let helper = Process()
        let readiness = Pipe()
        helper.executableURL = executable
        helper.arguments = ["--relaunch", String(getpid())]
        helper.standardOutput = readiness
        try helper.run()
        // This bounded handshake prevents a fast parent shutdown from changing
        // getppid() before the newly exec'd helper can validate it.
        var descriptor = pollfd(fd: readiness.fileHandleForReading.fileDescriptor,
                                events: Int16(POLLIN), revents: 0)
        guard Darwin.poll(&descriptor, 1, 2_000) > 0,
              descriptor.revents & Int16(POLLIN) != 0,
              String(data: readiness.fileHandleForReading.availableData, encoding: .utf8) == "KOMEK_RELAUNCH_READY\n" else {
            throw RelaunchFailure()
        }
        NSApp.terminate(nil)
    }

    private struct RelaunchFailure: LocalizedError {
        var errorDescription: String? { "Не удалось подготовить перезапуск Komek.AI. Повторите попытку." }
    }

    private static func fail(_ message: String, code: Int32) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(code)
    }
}
