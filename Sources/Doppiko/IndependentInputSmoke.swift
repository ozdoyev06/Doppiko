import AppKit
import CoreGraphics
import Foundation

/// Explicit native-only QA against a disposable window owned by Doppiko.
/// No API, screenshots, keyboard input, cursor warping or user-app actions.
@MainActor
enum IndependentInputSmoke {
    private final class Fixture: NSObject {
        var count = 0
        @objc func press(_ sender: Any?) { count += 1 }
    }

    static func run() async -> Int32 {
        guard DesktopPermissions.accessibilityGranted, !DesktopPermissions.screenLocked else {
            return report(["passed": false, "stage": "accessibility_or_session"])
        }
        let fixture = Fixture()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 148),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Doppiko · Local input check"
        window.isReleasedWhenClosed = false
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 360, height: 148))
        let button = NSButton(title: "Disposable test button", target: fixture, action: #selector(Fixture.press(_:)))
        button.frame = CGRect(x: 24, y: 86, width: 260, height: 32)
        let field = NSTextField(frame: CGRect(x: 24, y: 30, width: 300, height: 28))
        field.stringValue = "Original fixture text"
        content.addSubview(button); content.addSubview(field)
        window.contentView = content
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let desktop = DesktopController()
        desktop.failSafeEnabled = false
        desktop.reducedMotion = true
        defer { desktop.stop(); window.orderOut(nil); window.close() }
        try? await Task.sleep(nanoseconds: 180_000_000)
        // Read-only observation. The test never restores or changes this point.
        let before = CGEvent(source: nil)?.location
        var fields: [String: Any] = ["networkUsed": false, "userAppsUsed": false, "passed": false]
        var stage = "native_press"
        func point(of view: NSView) -> CGPoint {
            let local = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            let global = window.convertPoint(toScreen: local)
            return CGPoint(x: global.x, y: CGDisplayBounds(CGMainDisplayID()).height - global.y)
        }
        do {
            let result = try await IndependentDesktopInput.click(at: point(of: button), button: .left, count: 1)
            try await Task.sleep(nanoseconds: 30_000_000)
            fields["buttonActivated"] = result == .activated(processID: ProcessInfo.processInfo.processIdentifier) && fixture.count == 1
            fields["returnedTargetPIDMatchesFixture"] = result.processID == ProcessInfo.processInfo.processIdentifier
            stage = "native_focus"
            let focus = try await IndependentDesktopInput.click(at: point(of: field), button: .left, count: 1)
            try await Task.sleep(nanoseconds: 30_000_000)
            let focused: Bool
            if case .textFocused = focus { focused = field.currentEditor() != nil } else { focused = false }
            fields["fieldFocused"] = focused
            fields["textUnchanged"] = field.stringValue == "Original fixture text"
            stage = "unsupported_double_click"
            do {
                _ = try await IndependentDesktopInput.click(at: point(of: button), button: .left, count: 2)
                fields["doubleClickRejected"] = false
            } catch is IndependentInputError { fields["doubleClickRejected"] = fixture.count == 1 }
            stage = "virtual_move_and_annotation"
            let target = point(of: button)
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
            fields["buttonCount"] = fixture.count
            fields["passed"] = fields["buttonActivated"] as? Bool == true && focused
                && fields["textUnchanged"] as? Bool == true && fields["doubleClickRejected"] as? Bool == true
                && fields["returnedTargetPIDMatchesFixture"] as? Bool == true
                && fields["pointLingersAfterDwell"] as? Bool == true
                && unchanged && desktop.completedCursorTraceCount == 1 && fixture.count == 1
        } catch {
            fields["stage"] = stage
            fields["errorCode"] = (error as NSError).code
            fields["error"] = error.localizedDescription
        }
        return report(fields)
    }

    private static func report(_ fields: [String: Any]) -> Int32 {
        if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) { print("INDEPENDENT_INPUT_CHECK " + text) }
        return fields["passed"] as? Bool == true ? 0 : 1
    }
}
