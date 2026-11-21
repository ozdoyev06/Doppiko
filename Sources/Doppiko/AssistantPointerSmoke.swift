import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Free native QA. All input is confined to a disposable owned window; the
/// custom view has no AX action and counts actual AppKit mouse deliveries.
@MainActor
enum AssistantPointerSmoke {
    private enum CheckError: Error { case environment, delivery(String) }

    static func run(reportURL: URL) async -> Int32 {
        let began = Date(), ownPID = ProcessInfo.processInfo.processIdentifier
        var report: [String: Any] = ["passed": false, "networkUsed": false, "apiRequests": 0,
            "screenshotsSaved": false, "userFilesUsed": false, "externalAppsTargeted": false,
            "stage": "permission", "mode": "assistant"]
        guard DesktopPermissions.accessibilityGranted, !DesktopPermissions.screenLocked,
              let screen = NSScreen.main ?? NSScreen.screens.first else {
            report["reason"] = "accessibility_or_session_unavailable"
            report["inconclusive"] = true
            return output(report, to: reportURL, began: began)
        }

        let previous = NSWorkspace.shared.frontmostApplication
        let previousPolicy = NSApp.activationPolicy()
        let previousMenu = NSApp.mainMenu
        let originalPointer = CGEvent(source: nil)?.location
        let desktop = DesktopController(textObservationProvider: { nil })
        desktop.configureCursor(preferences: .init(showsCaptions: false, controlMode: .assistant))
        desktop.failSafeEnabled = false // Explicit fixture owns Escape + focus/deadline watchdogs.
        desktop.beginTask()
        let state = FixtureState()
        let window = FixtureWindow(contentRect: screen.frame, styleMask: .borderless,
                                   backing: .buffered, defer: false)
        let content = FixtureView(frame: CGRect(origin: .zero, size: screen.frame.size), state: state)
        window.contentView = content
        window.state = state
        window.backgroundColor = NSColor(white: 0.055, alpha: 1)
        window.isOpaque = true; window.hasShadow = false; window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        // Feedback sits above this fixture, while Dock/desktop widgets cannot
        // cover an action point and receive an accidental diagnostic click.
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        state.stopInput = { [weak desktop] in desktop?.stop(restoreDesktop: false) }
        var timer: Timer?
        var observer: NSObjectProtocol?
        var cleanedUp = false
        func cleanup() {
            guard !cleanedUp else { return }
            cleanedUp = true
            let stillOwned = NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID
                && window.isKeyWindow && window.isVisible && !DesktopPermissions.screenLocked
            state.monitoring = false
            state.operation?.cancel(); state.operation = nil
            timer?.invalidate(); timer = nil
            if let observer { NotificationCenter.default.removeObserver(observer) }
            desktop.stop(restoreDesktop: false)
            report["systemCursorRestored"] = desktop.isSystemCursorRestored
            // A changed foreground app belongs to the user. Never steal it
            // back, or move their pointer after an interruption.
            if stillOwned && !state.cancelled, let originalPointer {
                CGWarpMouseCursorPosition(originalPointer)
                report["originalPointerRestored"] = true
            } else { report["originalPointerRestored"] = false }
            window.orderOut(nil); window.close()
            NSApp.mainMenu = previousMenu
            NSApp.setActivationPolicy(previousPolicy)
            if stillOwned && !state.cancelled, let previous,
               previous.processIdentifier != ownPID, !previous.isTerminated {
                _ = previous.activate(options: [])
            }
        }
        defer { cleanup() }

        do {
            NSApp.setActivationPolicy(.accessory)
            // This entry point intentionally skips AppDelegate. Supply the
            // standard responder-chain shortcut just as the real app does;
            // a bare NSApplication has no Edit menu for Command+A.
            let menu = NSMenu()
            let appItem = NSMenuItem(); menu.addItem(appItem)
            let appMenu = NSMenu(title: "Doppiko"); appItem.submenu = appMenu
            appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            let editItem = NSMenuItem(); menu.addItem(editItem)
            let editMenu = NSMenu(title: "Edit"); editItem.submenu = editMenu
            editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
            NSApp.mainMenu = menu
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.orderFrontRegardless()
            window.makeFirstResponder(content.target)
            CATransaction.flush()
            let readyDeadline = Date().addingTimeInterval(1.5)
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != ownPID || !window.isKeyWindow {
                guard Date() < readyDeadline else { throw CheckError.environment }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            // LaunchServices can briefly finish a pending activation after
            // the first foreground observation. Let that settle before the
            // watchdog is armed, then verify ownership again without input.
            try await Task.sleep(nanoseconds: 250_000_000)
            try requireOwned(window, state: state)
            state.monitoring = true
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                object: window, queue: .main) { _ in
                    MainActor.assumeIsolated { if state.monitoring { state.cancel(reason: "fixture_lost_focus") } }
                }
            let watchdog = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard state.monitoring, !state.cancelled else { return }
                    state.cursorObserved = state.cursorObserved || desktop.hasAICursor
                    if Date().timeIntervalSince(began) > 40 { state.cancel(reason: "fixture_deadline") }
                    else if DesktopPermissions.screenLocked || !window.isVisible || !window.isKeyWindow
                        || NSWorkspace.shared.frontmostApplication?.processIdentifier != ownPID {
                        state.cancel(reason: "fixture_lost_focus")
                    }
                }
            }
            timer = watchdog
            RunLoop.main.add(watchdog, forMode: .common)

            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                ?? CGMainDisplayID()
            let bounds = CGDisplayBounds(displayID)
            // Geometry only: this diagnostic does not capture or retain pixels.
            let snapshot = DesktopSnapshot(jpegData: Data(), width: Int(bounds.width), height: Int(bounds.height),
                displayBounds: bounds, displayID: displayID, cursor: .zero, trail: [], capturedAt: Date())
            func coordinate(_ point: CGPoint) -> [String: Any] {
                ["x": Double(point.x - bounds.minX), "y": Double(point.y - bounds.minY)]
            }
            func perform(_ action: [String: Any], at points: [CGPoint], stage: String) async throws {
                report["stage"] = stage
                try requireOwned(window, state: state)
                guard points.allSatisfy({ ownsHit(at: $0, window: window) }) else { throw CheckError.environment }
                let operation = Task { @MainActor in try await desktop.perform(action, snapshot: snapshot) }
                state.operation = operation
                defer { state.operation = nil }
                _ = try await operation.value
                try requireOwned(window, state: state)
                try await Task.sleep(nanoseconds: 50_000_000)
                try requireOwned(window, state: state)
            }
            let target = quartzPoint(in: content.target, window: window)
            let point = coordinate(target)
            var action = point
            action["action"] = "click"
            try await perform(action, at: [target], stage: "single_click")
            guard state.downs == 1, state.ups == 1 else { throw CheckError.delivery("single_click_not_delivered") }
            report["singleClickDelivered"] = true

            action["action"] = "double_click"
            try await perform(action, at: [target], stage: "double_click")
            guard state.downs == 3, state.ups == 3, Array(state.clickCounts.suffix(2)) == [1, 2] else {
                throw CheckError.delivery("double_click_not_delivered")
            }
            report["doubleClickDelivered"] = true

            action["action"] = "click"; action["button"] = "right"
            try await perform(action, at: [target], stage: "right_click")
            guard state.rightDowns == 1, state.rightUps == 1 else { throw CheckError.delivery("right_click_not_delivered") }
            report["rightClickDelivered"] = true

            let start = CGPoint(x: target.x - 150, y: target.y)
            let end = CGPoint(x: target.x + 150, y: target.y + 30)
            let path = [start, CGPoint(x: target.x - 50, y: target.y - 20), end]
            try await perform(["action": "drag", "path": path.map(coordinate)], at: path, stage: "drag")
            guard state.downs == 4, state.ups == 4, state.drags > 0, state.dragDistance > 200 else {
                throw CheckError.delivery("drag_not_delivered")
            }
            report["dragDelivered"] = true
            let previousDrags = state.drags
            try await perform(["action": "drag", "path": [start, end].map(coordinate)], at: [start, end], stage: "straight_drag")
            guard state.drags > previousDrags else { throw CheckError.delivery("straight_drag_not_delivered") }
            report["straightDragDelivered"] = true

            action = point; action["action"] = "scroll"; action["delta_y"] = 120
            try await perform(action, at: [target], stage: "scroll")
            guard state.scrolls > 0, abs(state.scrollDelta) > 0 else { throw CheckError.delivery("scroll_not_delivered") }
            report["scrollDelivered"] = true

            let fieldPoint = quartzPoint(in: content.field, window: window)
            action = coordinate(fieldPoint); action["action"] = "click"
            try await perform(action, at: [fieldPoint], stage: "text_focus")
            guard content.field.currentEditor() != nil else { throw CheckError.delivery("text_not_focused") }
            try await perform(["action": "key", "keys": ["CMD", "A"]], at: [fieldPoint], stage: "select_text")
            let editor = content.field.currentEditor()
            let selectionApplied = editor?.selectedRange == NSRange(location: 0, length: editor?.string.utf16.count ?? 0)
            report["selectAllApplied"] = selectionApplied
            guard selectionApplied else { throw CheckError.delivery("selection_not_applied") }
            let text = "Pointer QA café 42"
            try await perform(["action": "type", "text": text], at: [fieldPoint], stage: "unicode_typing")
            report["typedTextMatches"] = content.field.currentEditor()?.string == text
            report["typedSuffixMatches"] = content.field.currentEditor()?.string.hasSuffix(text) == true
            report["originalSeedStillPresent"] = content.field.currentEditor()?.string.contains("Disposable text") == true
            guard content.field.currentEditor()?.string == text else { throw CheckError.delivery("unicode_not_delivered") }
            report["unicodeTypingDelivered"] = true
            try await perform(["action": "key", "keys": ["BACKSPACE"]], at: [fieldPoint], stage: "key_edit")
            guard content.field.currentEditor()?.string == String(text.dropLast()) else {
                throw CheckError.delivery("key_not_delivered")
            }
            report["keyboardDelivered"] = true

            let annotation = quartzPoint(in: content.annotation, window: window)
            let leftTop = CGPoint(x: annotation.x - 60, y: annotation.y - 25)
            let rightBottom = CGPoint(x: annotation.x + 60, y: annotation.y + 25)
            let downCountBeforeDrawing = state.windowMouseDowns
            action = coordinate(leftTop); action["action"] = "draw"; action["shape"] = "circle"
            action["width"] = 120; action["height"] = 50; action["text"] = "Local check"
            try await perform(action, at: [leftTop, rightBottom], stage: "circle_annotation")
            guard desktop.completedCursorTraceCount >= 1, desktop.hasActiveDrawings,
                  state.windowMouseDowns == downCountBeforeDrawing else { throw CheckError.delivery("annotation_not_completed") }
            report["circleAnnotationCompleted"] = true
            report["annotationDidNotPressUnderlyingControl"] = true
            let countBeforeText = desktop.completedCursorTraceCount
            action = coordinate(CGPoint(x: annotation.x - 100, y: annotation.y))
            action["action"] = "draw"; action["shape"] = "text"; action["text"] = "Local check"
            try await perform(action, at: [annotation], stage: "text_annotation")
            guard desktop.completedCursorTraceCount == countBeforeText + 1,
                  state.windowMouseDowns == downCountBeforeDrawing else { throw CheckError.delivery("text_annotation_not_completed") }
            report["textAnnotationCompleted"] = true
            action = point; action["action"] = "scroll"; action["delta_y"] = -80; action["keys"] = ["CTRL"]
            try await perform(action, at: [target], stage: "modified_scroll")
            guard state.lastScrollModifiers.contains(.control) else { throw CheckError.delivery("scroll_modifier_missing") }
            action["keys"] = []
            try await perform(action, at: [target], stage: "unmodified_scroll")
            guard !state.lastScrollModifiers.contains(.control) else { throw CheckError.delivery("scroll_modifier_leaked") }
            report["modifiedScrollDeliveredAndReleased"] = true
            desktop.setCompanionEnabled(true)
            desktop.beginTask()
            try await Task.sleep(nanoseconds: 350_000_000)
            guard desktop.hasAICursor, desktop.isSystemCursorRestored else { throw CheckError.delivery("idle_companion_missing") }
            report["idleCompanionVisible"] = true
            desktop.setCompanionEnabled(false)

            report["passed"] = state.cursorObserved && desktop.cursorPreferences.controlMode == .assistant
            if report["passed"] as? Bool != true { report["reason"] = "assistant_pointer_not_observed" }
            report["stage"] = "complete"
        } catch {
            if case CheckError.delivery(let reason) = error { report["reason"] = reason }
            else { report["reason"] = state.cancelReason ?? "owned_fixture_or_input_unavailable" }
            report["detail"] = String(error.localizedDescription.prefix(800))
            report["errorCode"] = (error as NSError).code
            if report["stage"] as? String == "permission" { report["inconclusive"] = true }
        }
        report["customMouseDowns"] = state.downs; report["customMouseUps"] = state.ups
        report["customRightDowns"] = state.rightDowns; report["customRightUps"] = state.rightUps
        report["dragEvents"] = state.drags; report["dragDistance"] = state.dragDistance
        report["scrollEvents"] = state.scrolls; report["ownNativeEvents"] = state.ownNativeEvents
        report["windowMouseDowns"] = state.windowMouseDowns; report["windowMouseUps"] = state.windowMouseUps
        report["animatedCursorObserved"] = state.cursorObserved
        report["completedCursorTraces"] = desktop.completedCursorTraceCount
        report["cancelled"] = state.cancelled
        cleanup()
        return output(report, to: reportURL, began: began)
    }

    private static func requireOwned(_ window: NSWindow, state: FixtureState) throws {
        try Task.checkCancellation()
        guard !state.cancelled, !DesktopPermissions.screenLocked, window.isVisible, window.isKeyWindow,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier else {
            throw CheckError.environment
        }
    }

    private static func quartzPoint(in view: NSView, window: NSWindow) -> CGPoint {
        let cocoa = window.convertPoint(toScreen: view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil))
        return CGPoint(x: cocoa.x, y: CGDisplayBounds(CGMainDisplayID()).height - cocoa.y)
    }

    private static func ownsHit(at point: CGPoint, window: NSWindow) -> Bool {
        guard let stack = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return false }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let passThrough = Set(NSApp.windows.filter { $0.ignoresMouseEvents }.map(\.windowNumber))
        for item in stack {
            guard (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0 > 0,
                  let number = (item[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let dictionary = item[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary), rect.contains(point) else { continue }
            if (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ownPID,
               passThrough.contains(number) { continue }
            return number == window.windowNumber
                && (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ownPID
        }
        return false
    }

    private static func output(_ base: [String: Any], to url: URL, began: Date) -> Int32 {
        var report = base
        report["seconds"] = Date().timeIntervalSince(began)
        do {
            let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            if let text = String(data: data, encoding: .utf8) { print("ASSISTANT_POINTER_CHECK " + text) }
        } catch { return 74 }
        return report["passed"] as? Bool == true ? 0 : report["inconclusive"] as? Bool == true ? 2 : 1
    }

    @MainActor private final class FixtureState {
        var downs = 0, ups = 0, rightDowns = 0, rightUps = 0, drags = 0, scrolls = 0, ownNativeEvents = 0
        var windowMouseDowns = 0, windowMouseUps = 0
        var clickCounts: [Int] = []
        var dragDistance: Double = 0, scrollDelta: Double = 0
        var dragStart: CGPoint?
        var lastScrollModifiers: NSEvent.ModifierFlags = []
        var monitoring = false, cancelled = false, cursorObserved = false
        var cancelReason: String?
        var operation: Task<String, Error>?
        var stopInput: (() -> Void)?
        func cancel(reason: String) {
            guard !cancelled else { return }
            cancelled = true; cancelReason = reason
            operation?.cancel(); stopInput?()
        }
        func accept(_ event: NSEvent) -> Bool {
            guard DesktopInputOrigin.isOwnEvent(event) else {
                cancel(reason: "physical_input_in_fixture")
                return false
            }
            ownNativeEvents += 1
            return true
        }
    }

    @MainActor private final class FixtureWindow: NSWindow {
        weak var state: FixtureState?
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
        override func sendEvent(_ event: NSEvent) {
            if let state, state.monitoring {
                let own = DesktopInputOrigin.isOwnEvent(event)
                switch event.type {
                case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                    if own { state.windowMouseDowns += 1 }
                    else { state.cancel(reason: "physical_input_in_fixture") }
                case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                    if own { state.windowMouseUps += 1 }
                case .keyDown, .scrollWheel, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                    if !own { state.cancel(reason: event.type == .keyDown && event.keyCode == 53
                        ? "escape" : "physical_input_in_fixture") }
                default: break
                }
            }
            super.sendEvent(event)
        }
        override func cancelOperation(_ sender: Any?) { state?.cancel(reason: "escape") }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { state?.cancel(reason: "escape") } else { super.keyDown(with: event) }
        }
    }

    @MainActor private final class InputView: NSView {
        weak var state: FixtureState?
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard let state, state.accept(event) else { return }
            state.downs += 1; state.clickCounts.append(event.clickCount); state.dragStart = event.locationInWindow
        }
        override func mouseUp(with event: NSEvent) {
            guard let state, state.accept(event) else { return }
            state.ups += 1
        }
        override func rightMouseDown(with event: NSEvent) {
            guard let state, state.accept(event) else { return }; state.rightDowns += 1
        }
        override func rightMouseUp(with event: NSEvent) {
            guard let state, state.accept(event) else { return }; state.rightUps += 1
        }
        override func mouseDragged(with event: NSEvent) {
            guard let state, state.accept(event) else { return }
            state.drags += 1
            if let start = state.dragStart {
                state.dragDistance = max(state.dragDistance, Double(hypot(event.locationInWindow.x - start.x,
                                                                         event.locationInWindow.y - start.y)))
            }
        }
        override func scrollWheel(with event: NSEvent) {
            guard let state, state.accept(event) else { return }
            state.lastScrollModifiers = event.modifierFlags
            state.scrolls += 1; state.scrollDelta += Double(event.scrollingDeltaY)
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(white: 0.14, alpha: 1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).fill()
            ("Native mouse target · no AXPress" as NSString).draw(at: CGPoint(x: 22, y: bounds.midY - 8),
                withAttributes: [.font: NSFont.systemFont(ofSize: 17), .foregroundColor: NSColor.white])
        }
    }

    @MainActor private final class FixtureView: NSView {
        let target = InputView()
        let field = NSTextField()
        let annotation = NSView()
        init(frame: CGRect, state: FixtureState) {
            super.init(frame: frame)
            let heading = NSTextField(labelWithString: "Doppiko · local input check")
            heading.font = .systemFont(ofSize: 26, weight: .medium); heading.textColor = .white
            heading.frame = CGRect(x: bounds.midX - 260, y: bounds.midY + 180, width: 520, height: 40)
            heading.alignment = .center; addSubview(heading)
            let note = NSTextField(labelWithString: "Escape cancels · No OpenAI requests · No user files")
            note.font = .systemFont(ofSize: 13); note.textColor = NSColor(white: 0.6, alpha: 1)
            note.frame = CGRect(x: bounds.midX - 260, y: bounds.midY + 145, width: 520, height: 24)
            note.alignment = .center; addSubview(note)
            target.state = state
            target.setAccessibilityElement(false)
            target.frame = CGRect(x: bounds.midX - 220, y: bounds.midY - 5, width: 440, height: 125)
            addSubview(target)
            field.frame = CGRect(x: bounds.midX - 220, y: bounds.midY - 70, width: 440, height: 32)
            field.stringValue = "Disposable text"
            field.font = .systemFont(ofSize: 17)
            addSubview(field)
            annotation.frame = CGRect(x: bounds.midX - 140, y: bounds.midY - 210, width: 280, height: 90)
            addSubview(annotation)
        }
        required init?(coder: NSCoder) { return nil }
    }
}
