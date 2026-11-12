import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Explicit native-only QA against a disposable, separate Doppiko process.
/// No API, screenshots, keyboard input, cursor warping or user-app actions.
@MainActor
enum IndependentInputSmoke {
    private static let originalText = "Original fixture text"
    private static var retainedFixture: Fixture?

    private struct Status: Codable {
        let marker: String
        let pid: pid_t
        let buttonX: Double
        let buttonY: Double
        let fieldX: Double
        let fieldY: Double
        let count: Int
        let fieldFocused: Bool
        let textUnchanged: Bool
        var buttonPoint: CGPoint { CGPoint(x: buttonX, y: buttonY) }
        var fieldPoint: CGPoint { CGPoint(x: fieldX, y: fieldY) }
    }

    @MainActor
    private final class Fixture: NSObject, NSTextFieldDelegate {
        var count = 0
        let window: NSWindow
        let button: NSButton
        let field: NSTextField
        var publish: (() -> Void)?
        init(title: String) {
            window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 148),
                              styleMask: [.titled], backing: .buffered, defer: false)
            button = NSButton(title: "Disposable test button", target: nil, action: nil)
            field = NSTextField(frame: CGRect(x: 24, y: 30, width: 300, height: 28))
            super.init()
            window.title = title
            window.isReleasedWhenClosed = false
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let content = NSView(frame: CGRect(x: 0, y: 0, width: 360, height: 148))
            button.target = self
            button.action = #selector(press(_:))
            button.frame = CGRect(x: 24, y: 86, width: 260, height: 32)
            field.stringValue = IndependentInputSmoke.originalText
            field.delegate = self
            content.addSubview(button)
            content.addSubview(field)
            window.contentView = content
        }
        func show() {
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.orderFrontRegardless()
        }
        func point(of view: NSView) -> CGPoint {
            let local = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            let global = window.convertPoint(toScreen: local)
            return CGPoint(x: global.x, y: CGDisplayBounds(CGMainDisplayID()).height - global.y)
        }
        @objc func press(_ sender: Any?) { count += 1; publish?() }
        func controlTextDidBeginEditing(_ notification: Notification) { publish?() }
        func controlTextDidEndEditing(_ notification: Notification) { publish?() }
    }

    /// Internal child entry point. It never creates AppModel or an AI client.
    static func runFixture(marker: String) {
        guard UUID(uuidString: marker) != nil else { exit(64) }
        let directory = fixtureDirectory(marker)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attributes[.type] as? FileAttributeType) == .typeDirectory else { exit(65) }
        NSApp.setActivationPolicy(.accessory)
        let fixture = Fixture(title: "Doppiko Input Fixture " + marker)
        retainedFixture = fixture
        fixture.publish = { [weak fixture] in
            guard let fixture else { return }
            let button = fixture.point(of: fixture.button), field = fixture.point(of: fixture.field)
            let status = Status(marker: marker, pid: ProcessInfo.processInfo.processIdentifier,
                buttonX: button.x, buttonY: button.y, fieldX: field.x, fieldY: field.y,
                count: fixture.count, fieldFocused: fixture.field.currentEditor() != nil,
                textUnchanged: fixture.field.stringValue == originalText)
            guard let data = try? JSONEncoder().encode(status) else { return }
            let url = directory.appendingPathComponent("status.json")
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        fixture.show()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            fixture.publish?()
            try? await Task.sleep(for: .seconds(45))
            fixture.window.close()
            exit(0)
        }
    }

    static func run() async -> Int32 {
        guard DesktopPermissions.accessibilityGranted, !DesktopPermissions.screenLocked else {
            return report(["passed": false, "stage": "accessibility_or_session"])
        }
        NSApp.setActivationPolicy(.accessory)
        var fields: [String: Any] = ["networkUsed": false, "userAppsUsed": false, "passed": false]
        // Self-process AX can differ from the real client/server path. Record
        // only read-call error codes; never fake a pass by calling NSButton.
        let selfFixture = Fixture(title: "Doppiko · Read-only AX fixture")
        selfFixture.show()
        try? await Task.sleep(for: .milliseconds(180))
        let selfPoint = selfFixture.point(of: selfFixture.button)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        fields["selfProcessReadAudit"] = await Task.detached { readAudit(at: selfPoint, expectedPID: ownPID) }.value
        selfFixture.window.orderOut(nil)
        selfFixture.window.close()

        let marker = UUID().uuidString
        let directory = fixtureDirectory(marker)
        let child = Process()
        let desktop = DesktopController()
        desktop.failSafeEnabled = false
        desktop.reducedMotion = true
        defer {
            desktop.stop()
            if child.isRunning { child.terminate() }
            try? FileManager.default.removeItem(at: directory)
        }
        var stage = "child_fixture_start"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
            child.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["--independent-input-fixture", marker]
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            let pid = child.processIdentifier
            var state = try await waitStatus(marker: marker, pid: pid, directory: directory) { _ in true }
            fields["separateFixtureProcess"] = pid != ProcessInfo.processInfo.processIdentifier
            fields["fixturePID"] = pid
            let before = CGEvent(source: nil)?.location
            stage = "native_press"
            guard fixtureOwnsHit(at: state.buttonPoint, pid: pid) else { throw CheckFailure.hit }
            let buttonPoint = state.buttonPoint
            fields["childProcessReadAudit"] = await Task.detached { readAudit(at: buttonPoint, expectedPID: pid) }.value
            let result = try await IndependentDesktopInput.click(at: state.buttonPoint, button: .left, count: 1)
            state = try await waitStatus(marker: marker, pid: pid, directory: directory) { $0.count == 1 }
            fields["buttonActivated"] = result == .activated(processID: pid) && state.count == 1
            fields["returnedTargetPIDMatchesFixture"] = result.processID == pid
            stage = "native_focus"
            guard fixtureOwnsHit(at: state.fieldPoint, pid: pid) else { throw CheckFailure.hit }
            let focus = try await IndependentDesktopInput.click(at: state.fieldPoint, button: .left, count: 1)
            state = try await waitStatus(marker: marker, pid: pid, directory: directory) { $0.fieldFocused }
            let focused: Bool
            if case .textFocused = focus { focused = state.fieldFocused } else { focused = false }
            fields["fieldFocused"] = focused
            fields["textUnchanged"] = state.textUnchanged
            stage = "unsupported_double_click"
            guard fixtureOwnsHit(at: state.buttonPoint, pid: pid) else { throw CheckFailure.hit }
            fields["fixturePIDVerifiedBeforeActions"] = true
            do {
                _ = try await IndependentDesktopInput.click(at: state.buttonPoint, button: .left, count: 2)
                fields["doubleClickRejected"] = false
            } catch is IndependentInputError { fields["doubleClickRejected"] = state.count == 1 }
            stage = "virtual_move_and_annotation"
            let target = state.buttonPoint
            var displays = [CGDirectDisplayID](repeating: 0, count: 1)
            var count: UInt32 = 0
            let found = CGGetDisplaysWithPoint(target, 1, &displays, &count) == .success && count > 0
            let display = found ? displays[0] : CGMainDisplayID()
            let bounds = CGDisplayBounds(display)
            let snapshot = DesktopSnapshot(jpegData: Data(), width: Int(bounds.width), height: Int(bounds.height),
                displayBounds: bounds, displayID: display, cursor: .zero, trail: [], capturedAt: Date())
            desktop.beginTask()
            _ = try await desktop.perform(["action": "move", "x": target.x - bounds.minX, "y": target.y - bounds.minY], snapshot: snapshot)
            desktop.configureCursor(preferences: .init(controlMode: .system))
            desktop.beginTask()
            _ = try await desktop.perform(["action": "point", "x": target.x - bounds.minX,
                "y": target.y - bounds.minY, "text": "Here"], snapshot: snapshot)
            fields["pointLingersAfterDwell"] = desktop.hasAICursor
            _ = try await desktop.perform(["action": "draw", "shape": "circle", "x": target.x - bounds.minX,
                "y": target.y - bounds.minY, "width": 34, "height": 28], snapshot: snapshot)
            let after = CGEvent(source: nil)?.location
            let unchanged = before != nil && after != nil && hypot(after!.x - before!.x, after!.y - before!.y) < 0.5
            fields["hardwarePointerUnchanged"] = unchanged
            fields["annotationCompleted"] = desktop.completedCursorTraceCount == 1
            fields["buttonCount"] = state.count
            fields["passed"] = fields["buttonActivated"] as? Bool == true && focused && state.textUnchanged
                && fields["doubleClickRejected"] as? Bool == true
                && fields["returnedTargetPIDMatchesFixture"] as? Bool == true
                && fields["pointLingersAfterDwell"] as? Bool == true
                && unchanged && desktop.completedCursorTraceCount == 1 && state.count == 1
        } catch {
            fields["stage"] = stage
            fields["errorCode"] = (error as NSError).code
            fields["error"] = error.localizedDescription
        }
        return report(fields)
    }

    private static func fixtureDirectory(_ marker: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko-independent-" + marker, isDirectory: true)
    }

    private static func waitStatus(marker: String, pid: pid_t, directory: URL,
                                   matches: (Status) -> Bool) async throws -> Status {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        let url = directory.appendingPathComponent("status.json")
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            if let data = try? Data(contentsOf: url), data.count < 4096,
               let state = try? JSONDecoder().decode(Status.self, from: data),
               state.marker == marker, state.pid == pid, matches(state) { return state }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CheckFailure.status
    }

    private static func fixtureOwnsHit(at point: CGPoint, pid: pid_t) -> Bool {
        var element: AXUIElement?
        let system = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(system, 0.1)
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success,
              let element else { return false }
        var hitPID: pid_t = 0
        return AXUIElementGetPid(element, &hitPID) == .success && hitPID == pid
    }

    /// Fixed attribute/action names and error codes only. No user text is read.
    nonisolated private static func readAudit(at point: CGPoint, expectedPID: pid_t) -> [String: Int32] {
        var codes: [String: Int32] = [:]
        let system = AXUIElementCreateSystemWide()
        codes["system_timeout"] = AXUIElementSetMessagingTimeout(system, 0.1).rawValue
        var element: AXUIElement?
        let hit = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element)
        codes["hit"] = hit.rawValue
        guard hit == .success, let element else { return codes }
        var pid: pid_t = 0
        codes["pid"] = AXUIElementGetPid(element, &pid).rawValue
        codes["expected_pid_match"] = pid == expectedPID ? 1 : 0
        guard codes["pid"] == 0, pid == expectedPID else { return codes }
        codes["element_timeout"] = AXUIElementSetMessagingTimeout(element, 0.1).rawValue
        for attribute in [kAXRoleAttribute, kAXSubroleAttribute,
                          NSAccessibility.Attribute.containsProtectedContent.rawValue, kAXEnabledAttribute] {
            var value: CFTypeRef?
            codes[attribute] = AXUIElementCopyAttributeValue(element, attribute as CFString, &value).rawValue
        }
        var actions: CFArray?
        codes["actions"] = AXUIElementCopyActionNames(element, &actions).rawValue
        codes["has_press"] = (actions as? [String])?.contains(kAXPressAction as String) == true ? 1 : 0
        return codes
    }

    private enum CheckFailure: LocalizedError {
        case hit, status
        var errorDescription: String? {
            switch self {
            case .hit: return "The disposable child fixture does not own the target point. No input was sent."
            case .status: return "The disposable child fixture did not report the expected state."
            }
        }
    }

    private static func report(_ fields: [String: Any]) -> Int32 {
        if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) { print("INDEPENDENT_INPUT_CHECK " + text) }
        return fields["passed"] as? Bool == true ? 0 : 1
    }
}
