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
        let frontmostPID: pid_t
        let windowNumber: Int
        let isKeyWindow: Bool
        let isVisible: Bool
        let buttonX: Double
        let buttonY: Double
        let fieldX: Double
        let fieldY: Double
        let customX: Double
        let customY: Double
        let count: Int
        let nativeDownCount: Int
        let nativeUpCount: Int
        let fieldFocused: Bool
        let textUnchanged: Bool
        var buttonPoint: CGPoint { CGPoint(x: buttonX, y: buttonY) }
        var fieldPoint: CGPoint { CGPoint(x: fieldX, y: fieldY) }
        var customPoint: CGPoint { CGPoint(x: customX, y: customY) }
    }

    @MainActor
    private final class CustomClickView: NSView {
        var didDown: (() -> Void)?
        var didUp: (() -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { didDown?() }
        override func mouseUp(with event: NSEvent) { didUp?() }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(white: 0.15, alpha: 1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
            ("Custom control · no AXPress" as NSString).draw(at: CGPoint(x: 12, y: 12), withAttributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.white])
        }
    }

    @MainActor
    private final class Fixture: NSObject, NSTextFieldDelegate {
        var count = 0
        var nativeDownCount = 0
        var nativeUpCount = 0
        let window: NSWindow
        let button: NSButton
        let field: NSTextField
        let custom: CustomClickView
        var publish: (() -> Void)?
        init(title: String) {
            window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 212),
                              styleMask: [.titled], backing: .buffered, defer: false)
            button = NSButton(title: "Disposable test button", target: nil, action: nil)
            field = NSTextField(frame: CGRect(x: 24, y: 30, width: 300, height: 28))
            custom = CustomClickView(frame: CGRect(x: 24, y: 82, width: 300, height: 42))
            super.init()
            window.title = title
            window.isReleasedWhenClosed = false
            // Desktop widgets can sit above ordinary floating diagnostic
            // windows. The owned fixture must really own its visible points.
            window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let content = NSView(frame: CGRect(x: 0, y: 0, width: 360, height: 212))
            button.target = self
            button.action = #selector(press(_:))
            button.frame = CGRect(x: 24, y: 150, width: 260, height: 32)
            field.stringValue = IndependentInputSmoke.originalText
            field.delegate = self
            content.addSubview(button)
            content.addSubview(field)
            custom.setAccessibilityElement(false)
            custom.didDown = { [weak self] in self?.nativeDownCount += 1; self?.publish?() }
            custom.didUp = { [weak self] in self?.nativeUpCount += 1; self?.publish?() }
            content.addSubview(custom)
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
            let custom = fixture.point(of: fixture.custom)
            let status = Status(marker: marker, pid: ProcessInfo.processInfo.processIdentifier,
                frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,
                windowNumber: fixture.window.windowNumber, isKeyWindow: fixture.window.isKeyWindow,
                isVisible: fixture.window.isVisible,
                buttonX: button.x, buttonY: button.y, fieldX: field.x, fieldY: field.y,
                customX: custom.x, customY: custom.y, count: fixture.count,
                nativeDownCount: fixture.nativeDownCount, nativeUpCount: fixture.nativeUpCount,
                fieldFocused: fixture.field.currentEditor() != nil,
                textUnchanged: fixture.field.stringValue == originalText)
            let url = directory.appendingPathComponent("status.json")
            do {
                let data = try JSONEncoder().encode(status)
                try data.write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                let value = error as NSError
                let report: [String: Any] = ["stage": "fixture_status_publish", "domain": value.domain, "code": value.code]
                if let data = try? JSONSerialization.data(withJSONObject: report) {
                    let path = directory.appendingPathComponent("status-error.json")
                    try? data.write(to: path, options: .atomic)
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                }
            }
        }
        fixture.show()
        // Publishing is part of synchronous fixture construction. A child
        // whose window already exists must not depend on a nested async task
        // being resumed before the parent can observe its ready state.
        fixture.publish?()
        // Use common modes so native button tracking cannot suppress real
        // focus/counter publication or the bounded cleanup watchdog.
        let heartbeat = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { fixture.publish?() }
        }
        RunLoop.main.add(heartbeat, forMode: .common)
        let watchdog = Timer(timeInterval: 45, repeats: false) { _ in
            MainActor.assumeIsolated {
                heartbeat.invalidate()
                fixture.window.close()
                exit(0)
            }
        }
        RunLoop.main.add(watchdog, forMode: .common)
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
        // Two instances share a bundle identifier. Exclude this parent from
        // activation while its owned child establishes a genuine foreground
        // session; otherwise macOS can activate the parent instead.
        NSApp.setActivationPolicy(.prohibited)
        fields["parentPolicyDuringChildInput"] = NSApp.activationPolicy().rawValue
        defer { NSApp.setActivationPolicy(.accessory) }

        let marker = UUID().uuidString
        let directory = fixtureDirectory(marker)
        let child = Process()
        var childPID: pid_t?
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
            childPID = pid
            var state = try await waitStatus(marker: marker, pid: pid, directory: directory) { _ in true }
            fields["separateFixtureProcess"] = pid != ProcessInfo.processInfo.processIdentifier
            fields["fixturePID"] = pid
            stage = "child_fixture_foreground"
            guard let childApp = NSRunningApplication(processIdentifier: pid), !childApp.isTerminated else {
                throw CheckFailure.status
            }
            _ = childApp.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            state = try await waitStatus(marker: marker, pid: pid, directory: directory, timeout: 1.5) {
                $0.frontmostPID == pid && $0.isKeyWindow && $0.isVisible
                    && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            }
            fields["fixtureForegroundVerified"] = true
            fields["fixtureWindowNumber"] = state.windowNumber
            fields["fixtureWindowsBeforeInput"] = ownedWindows(pid: pid)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw CheckFailure.status }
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
            stage = "application_click_custom_control"
            guard fixtureOwnsHit(at: state.customPoint, pid: pid) else { throw CheckFailure.hit }
            let native = try await IndependentDesktopInput.click(at: state.customPoint, button: .left, count: 1)
            state = try await waitStatus(marker: marker, pid: pid, directory: directory) {
                $0.nativeDownCount == 1 && $0.nativeUpCount == 1
            }
            if case .applicationClickDispatched(let targetPID, let windowID) = native {
                fields["nativeApplicationTargetVerified"] = targetPID == pid && windowID != 0
            } else { fields["nativeApplicationTargetVerified"] = false }
            fields["customControlReceivedNativeDownUp"] = state.nativeDownCount == 1 && state.nativeUpCount == 1
            fields["applicationMouseEventsPosted"] = true
            fields["globalHardwareMouseEventsPosted"] = false
            stage = "unsupported_double_click"
            guard fixtureOwnsHit(at: state.buttonPoint, pid: pid) else { throw CheckFailure.hit }
            fields["fixturePIDVerifiedBeforeActions"] = true
            do {
                _ = try await IndependentDesktopInput.click(at: state.buttonPoint, button: .left, count: 2)
                fields["doubleClickRejected"] = false
            } catch is IndependentInputError { fields["doubleClickRejected"] = state.count == 1 }
            // Keep the parent excluded through AXPress/AX focus, which can
            // otherwise reactivate the wrong same-bundle instance. Only the
            // following visual tests require parent nonactivating windows.
            NSApp.setActivationPolicy(.accessory)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw CheckFailure.status }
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
            stage = "explicit_application_click_in_system_mode"
            _ = try await desktop.perform(["action": "click", "click_method": "application",
                "x": state.customPoint.x - bounds.minX, "y": state.customPoint.y - bounds.minY], snapshot: snapshot)
            state = try await waitStatus(marker: marker, pid: pid, directory: directory) {
                $0.nativeDownCount == 2 && $0.nativeUpCount == 2
            }
            fields["explicitApplicationClickReceived"] = state.nativeDownCount == 2 && state.nativeUpCount == 2
            fields["explicitApplicationClickPreservedPreference"] = desktop.cursorPreferences.controlMode == .system
            stage = "virtual_move_and_annotation"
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
                && fields["nativeApplicationTargetVerified"] as? Bool == true
                && fields["customControlReceivedNativeDownUp"] as? Bool == true
                && fields["explicitApplicationClickReceived"] as? Bool == true
                && fields["explicitApplicationClickPreservedPreference"] as? Bool == true
                && unchanged && desktop.completedCursorTraceCount == 1 && state.count == 1
        } catch {
            fields["stage"] = stage
            fields["errorCode"] = (error as NSError).code
            fields["error"] = error.localizedDescription
            fields["actualFrontmostPID"] = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            if let childPID {
                fields["fixtureWindowsAtFailure"] = ownedWindows(pid: childPID)
                fields["fixtureStatusRead"] = statusReadDiagnostic(in: directory)
                if let data = try? Data(contentsOf: directory.appendingPathComponent("status.json")), data.count < 4096,
                   let state = try? JSONDecoder().decode(Status.self, from: data), state.pid == childPID, state.marker == marker {
                    fields["fixtureReportedFrontmostPID"] = state.frontmostPID
                    fields["fixtureReportedKey"] = state.isKeyWindow
                    fields["fixtureReportedVisible"] = state.isVisible
                    fields["fixtureWindowNumber"] = state.windowNumber
                }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != childPID {
                    fields["inconclusive"] = true
                }
            }
            if stage == "child_fixture_foreground" || stage == "child_fixture_start" { fields["inconclusive"] = true }
        }
        return report(fields)
    }

    private static func fixtureDirectory(_ marker: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko-independent-" + marker, isDirectory: true)
    }

    private static func waitStatus(marker: String, pid: pid_t, directory: URL, timeout: TimeInterval = 2,
                                   matches: (Status) -> Bool) async throws -> Status {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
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

    private static func ownedWindows(pid: pid_t) -> [[String: Any]] {
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return windows.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid else { return nil }
            return ["windowNumber": window[kCGWindowNumber as String] ?? 0,
                    "layer": window[kCGWindowLayer as String] ?? -1,
                    "bounds": window[kCGWindowBounds as String] ?? [:],
                    "alpha": window[kCGWindowAlpha as String] ?? 0]
        }
    }

    private static func statusReadDiagnostic(in directory: URL) -> [String: Any] {
        let path = directory.appendingPathComponent("status.json")
        var result: [String: Any] = ["exists": FileManager.default.fileExists(atPath: path.path)]
        do {
            let data = try Data(contentsOf: path)
            result["bytes"] = data.count
            do {
                _ = try JSONDecoder().decode(Status.self, from: data)
                result["decoded"] = true
            } catch {
                result["decoded"] = false
                result["decodeError"] = String(describing: error)
            }
        } catch {
            result["readErrorDomain"] = (error as NSError).domain
            result["readErrorCode"] = (error as NSError).code
        }
        if let data = try? Data(contentsOf: directory.appendingPathComponent("status-error.json")), data.count < 2048,
           let value = try? JSONSerialization.jsonObject(with: data) { result["childPublishError"] = value }
        return result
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
        if fields["passed"] as? Bool == true { return 0 }
        return fields["inconclusive"] as? Bool == true ? 2 : 1
    }
}
