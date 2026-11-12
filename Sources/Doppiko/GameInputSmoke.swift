import AppKit
import CoreGraphics
import Foundation

/// Explicit native keyboard check in an owned disposable window.
/// No game/app launches, screenshots, microphone or API.
@MainActor
enum GameInputSmoke {
    private final class KeyView: NSView {
        struct Event {
            let code: UInt16
            let down: Bool
            let timestamp: TimeInterval
        }
        private(set) var events: [Event] = []
        private(set) var held: Set<UInt16> = []
        private(set) var sawBoth = false
        private(set) var dReleasedWhileWHeld = false
        private(set) var unrelatedEventCount = 0
        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }
        override func keyDown(with event: NSEvent) { record(event, down: true) }
        override func keyUp(with event: NSEvent) { record(event, down: false) }

        private func record(_ event: NSEvent, down: Bool) {
            guard event.keyCode == 13 || event.keyCode == 2 else {
                unrelatedEventCount += 1
                return
            }
            // Auto-repeat is not another ownership transition.
            if down, held.contains(event.keyCode) { return }
            events.append(.init(code: event.keyCode, down: down, timestamp: event.timestamp))
            if down { held.insert(event.keyCode) }
            else {
                if event.keyCode == 2, held.contains(13) { dReleasedWhileWHeld = true }
                held.remove(event.keyCode)
            }
            sawBoth = sawBoth || held == [13, 2]
            needsDisplay = true
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(white: 0.06, alpha: 1).setFill(); bounds.fill()
            ("Doppiko · native keyboard check" as NSString).draw(at: CGPoint(x: 24, y: 22), withAttributes: [
                .font: NSFont.systemFont(ofSize: 17, weight: .medium), .foregroundColor: NSColor(white: 0.94, alpha: 1)
            ])
            for (index, code) in [UInt16(13), UInt16(2)].enumerated() {
                let rect = CGRect(x: 24 + CGFloat(index) * 174, y: 70, width: 154, height: 82)
                NSColor(white: held.contains(code) ? 0.88 : 0.15, alpha: 1).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18).fill()
                let text = code == 13 ? "W · Throttle" : "D · Steering"
                (text as NSString).draw(in: rect.insetBy(dx: 14, dy: 29), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: NSColor(white: held.contains(code) ? 0.08 : 0.88, alpha: 1)
                ])
            }
            ("Only this disposable window receives the test keys." as NSString).draw(at: CGPoint(x: 24, y: 180), withAttributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 0.61, alpha: 1)
            ])
        }
        func heldDuration(_ code: UInt16) -> TimeInterval? {
            guard let down = events.first(where: { $0.code == code && $0.down }),
                  let up = events.first(where: { $0.code == code && !$0.down }) else { return nil }
            return up.timestamp - down.timestamp
        }
        func transitionCount(_ code: UInt16, down: Bool) -> Int {
            events.filter { $0.code == code && $0.down == down }.count
        }
    }

    static func run() async -> Int32 {
        var report: [String: Any] = ["passed": false, "outcome": "inconclusive", "networkUsed": false,
            "microphoneUsed": false, "screenshotsSaved": false, "userFilesUsed": false,
            "externalAppsTargeted": false, "mouseEventsPosted": false]
        let instanceGuard: GUIInstanceGuard
        do {
            guard let acquired = try GUIInstanceGuard.acquire() else {
                report["reason"] = "ordinary_gui_already_running"
                return output(report)
            }
            instanceGuard = acquired
        } catch {
            report["reason"] = "instance_guard_unavailable"
            report["errorCode"] = (error as NSError).code
            return output(report)
        }
        defer { withExtendedLifetime(instanceGuard) {} }
        guard DesktopPermissions.accessibilityGranted, !DesktopPermissions.screenLocked else {
            report["reason"] = "accessibility_or_session"
            return output(report)
        }
        guard let bundle = Bundle.main.bundleIdentifier, !bundle.isEmpty else {
            report["reason"] = "signed_app_bundle_required"
            return output(report)
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let previous = NSWorkspace.shared.frontmostApplication
        NSApp.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 396, height: 220),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Doppiko · Isolated game-input check"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = KeyView(frame: CGRect(x: 0, y: 0, width: 396, height: 220))
        window.contentView = view
        window.center()
        window.makeKeyAndOrderFront(nil)
        let responderAccepted = window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        let controller = GameInputController()
        defer {
            controller.stop()
            window.orderOut(nil); window.close()
            // Owned key releases happen before another app can regain focus.
            if let previous, previous.processIdentifier != ownPID {
                _ = previous.activate(options: [])
            }
        }
        let focusDeadline = ProcessInfo.processInfo.systemUptime + 1.5
        while ProcessInfo.processInfo.systemUptime < focusDeadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID,
               window.isKeyWindow, window.firstResponder === view { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard responderAccepted, !DesktopPermissions.screenLocked,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID,
              window.isKeyWindow, window.firstResponder === view else {
            report["reason"] = "fixture_not_frontmost_no_events_sent"
            return output(report)
        }
        report["ownForegroundConfirmed"] = true
        do {
            let request = GameInputRequest(targetBundleID: bundle, roles: [
                .init(role: .speed, keys: ["W"], durationSeconds: 0.65),
                .init(role: .steering, keys: ["D"], durationSeconds: 0.25)
            ])
            // The production controller rechecks own PID before EVERY down.
            let result = try await controller.perform(request, snapshot: nil, targetPID: ownPID)
            let releaseDeadline = ProcessInfo.processInfo.systemUptime + 0.4
            while (view.transitionCount(13, down: false) == 0 || view.transitionCount(2, down: false) == 0),
                  ProcessInfo.processInfo.systemUptime < releaseDeadline,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let wDuration = view.heldDuration(13), dDuration = view.heldDuration(2)
            let allUp = view.held.isEmpty && view.transitionCount(13, down: false) == 1 && view.transitionCount(2, down: false) == 1
            let durationsSeparated = wDuration.map { $0 >= 0.40 && $0 < 3 } == true
                && dDuration.map { $0 >= 0.12 && $0 < 2 } == true
                && (wDuration ?? 0) > (dDuration ?? 0) + 0.15
            let response = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
            let engineReleased = (response?["status"] as? String) == "completed"
                && (response?["heldKeys"] as? [String])?.isEmpty == true
            report["bothRolesObservedDown"] = view.sawBoth
            report["steeringReleasedWhileThrottleHeld"] = view.dReleasedWhileWHeld
            report["allObservedKeysReleased"] = allUp
            report["engineReleasedAllOwnedKeys"] = engineReleased
            report["independentHoldDurations"] = durationsSeparated
            if let wDuration { report["wHeldSeconds"] = wDuration }
            if let dDuration { report["dHeldSeconds"] = dDuration }
            report["expectedDownTransitions"] = view.transitionCount(13, down: true) == 1 && view.transitionCount(2, down: true) == 1
            report["unrelatedEvents"] = view.unrelatedEventCount
            let passed = view.sawBoth && view.dReleasedWhileWHeld && allUp && durationsSeparated && engineReleased
                && view.transitionCount(13, down: true) == 1 && view.transitionCount(2, down: true) == 1
                && view.unrelatedEventCount == 0
            report["passed"] = passed
            let externalInterference = view.unrelatedEventCount > 0
                || NSWorkspace.shared.frontmostApplication?.processIdentifier != ownPID
            report["outcome"] = passed ? "passed" : externalInterference ? "inconclusive" : "failed"
            report["reason"] = passed ? "native_owned_window_received_independent_holds"
                : externalInterference ? "external_input_or_focus_changed" : "native_event_sequence_not_verified"
        } catch is CancellationError {
            controller.stop()
            report["reason"] = "cancelled_or_user_takeover"
        } catch {
            controller.stop()
            report["reason"] = "controller_interrupted_or_input_unavailable"
            report["errorCode"] = (error as NSError).code
            // These messages contain controller diagnostics, never characters
            // or text from input events or another application's content.
            report["detail"] = error.localizedDescription
        }
        return output(report)
    }

    private static func output(_ report: [String: Any]) -> Int32 {
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
           let value = String(data: data, encoding: .utf8) { print("GAME_INPUT_CHECK " + value) }
        if report["passed"] as? Bool == true { return 0 }
        return report["outcome"] as? String == "inconclusive" ? 2 : 1
    }
}
