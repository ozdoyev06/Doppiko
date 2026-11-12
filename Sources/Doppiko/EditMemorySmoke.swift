import AppKit
import ApplicationServices
import Foundation

/// CLI-only, offline exercise of the real keyboard driver and edit journal.
/// Every input step is restricted to a uniquely titled child-process fixture.
@MainActor
enum EditMemorySmoke {
    private static let original = "  Doppiko — исходный текст.\nSecond line: café, λ.  \n"
    private static let replacement = "  Updated — готово.\nA second line.  \n"
    private static let fieldID = "doppiko-edit-memory-body"
    private static var fixtureWindow: NSWindow?
    private static var fixtureTextView: NSTextView?
    private enum Failure: Error { case focus, observation, journal }

    static func run() async -> Int32 {
        var checks = ["accessibility": AXIsProcessTrusted(), "postEventsAllowed": CGPreflightPostEventAccess(), "fixtureStarted": false,
                      "focusedTextArea": false, "originalObserved": false, "selectionNotJournaled": false,
                      "deletionObserved": false, "replacementObserved": false, "singleCheckpoint": false,
                      "verifiedAfter": false, "serializedExactly": false, "restoredExactly": false,
                      "newTaskSeparated": false, "noNetworkOrCapture": true]
        let previousApplication = NSWorkspace.shared.frontmostApplication
        let child = Process(), desktop = DesktopController()
        defer {
            desktop.stop()
            if child.isRunning { child.terminate() }
            previousApplication?.activate(options: [])
        }
        do {
            guard checks["accessibility"] == true else { throw Failure.focus }
            let marker = UUID().uuidString, title = "Doppiko Memory Fixture " + marker
            child.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["--edit-memory-fixture", marker]
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            checks["fixtureStarted"] = true

            func observation() -> DesktopTextObservation? {
                let frontmostChild = NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier
                checks["frontmostChild"] = frontmostChild
                guard child.isRunning, frontmostChild else { return nil }
                let observed = DesktopTextObserver.focused()
                checks["observerReturned"] = observed != nil
                guard let value = observed else { return nil }
                checks["windowMatches"] = value.windowTitle == title
                checks["roleMatches"] = value.elementRole == "AXTextArea"
                checks["identifierMatches"] = value.elementID == fieldID
                guard value.windowTitle == title, value.elementRole == "AXTextArea", value.elementID == fieldID else { return nil }
                return value
            }
            let deadline = Date().addingTimeInterval(3)
            var first: DesktopTextObservation?
            while first == nil && Date() < deadline {
                first = observation()
                if first == nil { try await Task.sleep(nanoseconds: 40_000_000) }
            }
            guard let first else { throw Failure.focus }
            checks["focusedTextArea"] = true
            checks["originalObserved"] = first.valueIsComplete && first.value == original
            guard checks["originalObserved"] == true else { throw Failure.observation }

            func sameField(_ value: DesktopTextObservation) -> Bool {
                value.appBundleID == first.appBundleID && value.appName == first.appName
                    && value.windowTitle == first.windowTitle && value.elementRole == first.elementRole
                    && value.elementID == first.elementID && value.valueIsComplete
            }
            var memory = ConversationMemory(), taskID = UUID()
            var beforeByID: [UUID: DesktopTextObservation] = [:]
            desktop.willEditText = { before, intended in
                guard observation().map(sameField) == true, sameField(before) else { return nil }
                let checkpoint = EditCheckpoint(taskID: taskID, appBundleID: before.appBundleID,
                    appName: before.appName, windowTitle: before.windowTitle, elementRole: before.elementRole,
                    elementID: before.elementID, elementLabel: before.elementLabel, before: before.value,
                    intendedAfter: intended, source: before.source, beforeIsComplete: before.valueIsComplete)
                let id = memory.beginEdit(checkpoint)
                if let id { beforeByID[id] = before }
                return id
            }
            desktop.didEditText = { id, after in
                let before = beforeByID[id]
                let verified = observation().map(sameField) == true && after.map { value in
                    sameField(value) && before?.appBundleID == value.appBundleID
                        && before?.windowTitle == value.windowTitle && before?.elementID == value.elementID
                } == true
                memory.finishEdit(id: id, after: verified ? after?.value : nil, verified: verified)
            }
            let snapshot = DesktopSnapshot(jpegData: Data(), width: 1, height: 1,
                displayBounds: CGRect(x: 0, y: 0, width: 1, height: 1), displayID: CGMainDisplayID(),
                cursor: .zero, trail: [], capturedAt: Date())
            func step(_ action: [String: Any]) async throws {
                // Do not send even a select-all to an unverified foreground app.
                guard observation().map(sameField) == true else { throw Failure.focus }
                _ = try await desktop.perform(action, snapshot: snapshot)
                try await Task.sleep(nanoseconds: 60_000_000)
                guard observation().map(sameField) == true else { throw Failure.focus }
            }
            desktop.beginTask()
            try await step(["action": "key", "keys": ["CMD", "A"]])
            checks["selectionNotJournaled"] = memory.edits.isEmpty
            checks["selectAllApplied"] = observation()?.selectedText?.utf8.elementsEqual(original.utf8) == true
            guard checks["selectAllApplied"] == true else { throw Failure.observation }
            try await step(["action": "key", "keys": ["BACKSPACE"]])
            checks["deletionObserved"] = observation()?.value == ""
            try await step(["action": "type", "text": replacement])
            checks["replacementObserved"] = observation()?.value == replacement
            checks["singleCheckpoint"] = memory.edits.count == 1
            guard let edit = memory.edits.first, checks["singleCheckpoint"] == true else { throw Failure.journal }
            checks["verifiedAfter"] = edit.before == original && edit.after == replacement
                && edit.canRestoreExactly && edit.hasVerifiedAfter
            let restored = try JSONDecoder().decode(ConversationMemory.self, from: JSONEncoder().encode(memory))
            guard let saved = restored.edit(id: edit.id) else { throw Failure.journal }
            checks["serializedExactly"] = saved == edit && saved.before == original && saved.after == replacement
            memory = restored
            taskID = UUID()
            desktop.beginTask()
            guard let restoreTarget = observation(), TextRestoreGuard.problem(checkpoint:saved,current:restoreTarget) == nil else { throw Failure.focus }
            try await desktop.restoreText(saved.before, target:restoreTarget, snapshot:snapshot)
            checks["restoredExactly"] = observation()?.value == original
            checks["newTaskSeparated"] = memory.edits.count == 2 && memory.edits.last?.taskID == taskID
                && memory.edits.last?.before == replacement && memory.edits.last?.after == original
        } catch { /* A failed guard posts no further input. Never log field contents. */ }
        let passed = checks.values.allSatisfy { $0 }
        checks["passed"] = passed
        if let data = try? JSONSerialization.data(withJSONObject: checks, options: .sortedKeys),
           let json = String(data: data, encoding: .utf8) { print(json) }
        return passed ? 0 : 1
    }

    static func runFixture(marker: String) {
        NSApp.setActivationPolicy(.regular)
        // Cocoa resolves Command+A through the standard Edit menu. A raw
        // NSApplication fixture has no nib/storyboard to supply this menu.
        let menu = NSMenu()
        let appItem = NSMenuItem(); menu.addItem(appItem)
        let appMenu = NSMenu(title: "Doppiko"); appItem.submenu = appMenu
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editItem = NSMenuItem(); menu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit"); editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = menu
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 280),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Doppiko Memory Fixture " + marker
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: scroll.bounds)
        text.isRichText = false
        text.isEditable = true
        text.isSelectable = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.identifier = NSUserInterfaceItemIdentifier(fieldID)
        text.setAccessibilityIdentifier(fieldID)
        text.setAccessibilityLabel("Memory fixture text")
        text.string = original
        scroll.documentView = text
        window.contentView?.addSubview(scroll)
        fixtureWindow = window
        fixtureTextView = text
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(text)
        NSApp.activate(ignoringOtherApps: true)
    }
}
