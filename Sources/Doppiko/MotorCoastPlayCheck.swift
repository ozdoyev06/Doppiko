import AppKit
import ImageIO

/// Explicit paid acceptance check using only the foreground Motor Coast window.
@MainActor
enum MotorCoastPlayCheck {
    enum Failure: Error { case missingGame, noGameWindow, badFrame, notCompleted }
    static func run() async -> Int32 {
        do { try await drive(); return 0 }
        catch { print("GAMEPLAY_CHECK failed: " + error.localizedDescription); return 1 }
    }
    private static func drive() async throws {
        guard let guardToken = try GUIInstanceGuard.acquire() else { throw GameInputError.busy }
        defer { withExtendedLifetime(guardToken) {} }
        let bundle = "app.zanderrroff.motorcoast.mac"
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { throw Failure.missingGame }
        let pid = app.processIdentifier
        let suite = "Doppiko.GameAcceptance." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure.badFrame }
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(taskCeiling: 0.12)
        let initial = ledger.estimatedSpent
        ledger.beginTask()
        let client = OpenAIClient(ledger: ledger)
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(), !DesktopPermissions.screenLocked else { throw DesktopError.screenPermission }
        let previous = NSWorkspace.shared.frontmostApplication
        _ = app.activate(options: [])
        try await Task.sleep(for: .milliseconds(450))
        func requireGame() throws {
            guard !app.isTerminated else { throw Failure.missingGame }
            guard !DesktopPermissions.screenLocked else { throw DesktopError.sessionLocked }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                throw GameInputError.invalid("Motor Coast lost foreground during the acceptance check.")
            }
        }
        let desktop = DesktopController()
        desktop.beginTask()
        let keys = GameInputController(resolveTarget: { name, expected in
            guard name == bundle, expected == nil || expected == pid, (try? requireGame()) != nil else { return nil }
            return pid
        })
        guard let url = app.bundleURL else { throw Failure.missingGame }
        let candidate = ApplicationCandidate(name: "Motor Coast", bundleID: bundle, url: url, processID: pid)
        let applications = ApplicationAgent(catalog: { _ in [candidate] }, launcher: { _ in
            try requireGame()
            return ApplicationLaunchReceipt(name: candidate.name, bundleID: bundle, url: url, processID: pid)
        })
        var frames = 0
        let output = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Doppiko/Diagnostics/gameplay-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        print("GAMEPLAY_CHECK frames directory: " + output.path)
        var observedThrottle = false
        var maxHeldSpeedKeys = 0
        func captureGameWindow() throws -> DesktopSnapshot {
            try requireGame()
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            guard let window = windows.first(where: {
                $0[kCGWindowOwnerPID as String] as? Int32 == pid && $0[kCGWindowLayer as String] as? Int == 0
            }), let id = window[kCGWindowNumber as String] as? UInt32,
            let boundsInfo = window[kCGWindowBounds as String] as? [String: Any],
            let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary) else { throw Failure.noGameWindow }
            guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, id, [.boundsIgnoreFraming, .nominalResolution]),
                  let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.78]) else { throw Failure.badFrame }
            return DesktopSnapshot(jpegData: jpeg, width: image.width, height: image.height, displayBounds: bounds,
                displayID: CGMainDisplayID(), cursor: .zero, trail: [], capturedAt: Date())
        }
        let model = AppModel(persistenceEnabled: false, userDefaults: defaults, networkEnabled: true, client: client,
            screenCapture: { _ in
                let frame = try captureGameWindow()
                frames += 1
                if frames <= 20 { try frame.jpegData.write(to: output.appendingPathComponent("frame-\(frames).jpg"), options: .atomic) }
                return frame
            }, gameInputController: keys, applicationAgent: applications, desktopAction: { arguments, snapshot in
                try requireGame()
                // During this check the only permitted menu interaction is the observed Resume button.
                let actions = arguments["action"] as? String == "batch" ? arguments["actions"] as? [[String: Any]] ?? [] : [arguments]
                guard !actions.isEmpty, actions.count <= 8 else { throw DesktopError.invalidAction("Empty or oversized game menu action group.") }
                for action in actions {
                    let kind = action["action"] as? String
                    if kind == "move" || kind == "wait" { continue }
                    guard kind == "click", action["keys"] == nil,
                          let x = action["x"] as? NSNumber, let y = action["y"] as? NSNumber,
                          (0.30...0.70).contains(x.doubleValue / Double(snapshot.width)),
                          (0.317...0.385).contains(y.doubleValue / Double(snapshot.height)) else {
                        throw DesktopError.invalidAction("This check permits Resume and gameplay keys only.")
                    }
                }
                print("GAMEPLAY_CHECK dispatch menu input: " + actions.compactMap { $0["action"] as? String }.joined(separator: ","))
                return try await desktop.perform(arguments, snapshot: snapshot, gameInput: true)
            }, uiInspection: { _ in try requireGame(); return "Motor Coast, foreground bundle " + bundle })
        defer {
            model.shutdown(); keys.stop(); desktop.stop()
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { _ = previous?.activate(options: []) }
        }
        model.computerEnabled = true; model.screenEnabled = true; model.isKeyConfigured = true
        model.soundEnabled = false; model.decisionsEnabled = false; model.webSearchEnabled = false
        model.send("Играй в уже открытую Motor Coast. Если на паузе, нажми Продолжить. Разгоняй машину по направлению к трамплину 2 секунды клавиатурой, затем прочитай скорость на экране. Не меняй машину и не сбрасывай заезд.", showConversation: false, inputOrigin: .voice)
        let deadline = Date().addingTimeInterval(120)
        var throttleFrames = 0
        var nextSample = Date.distantPast
        while model.isBusy, Date() < deadline {
            if let data = keys.statusString.data(using: .utf8),
               let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               status["targetPID"] as? Int32 == pid, let held = status["heldKeys"] as? [String],
               held.contains("W") || held.contains("UP") {
                observedThrottle = true
                maxHeldSpeedKeys = max(maxHeldSpeedKeys, held.count)
                if throttleFrames < 5, Date() >= nextSample {
                    throttleFrames += 1
                    nextSample = Date().addingTimeInterval(0.4)
                    try captureGameWindow().jpegData.write(to: output.appendingPathComponent("throttle-\(throttleFrames).jpg"))
                }
            }
            try await Task.sleep(for: .milliseconds(75))
        }
        let passed = !model.isBusy && model.lastError == nil && observedThrottle && frames > 1
        print("GAMEPLAY_CHECK agentFinished=\(!model.isBusy) passed=\(passed) paused=\(model.gamePausedForFocus) frames=\(frames) observedThrottle=\(observedThrottle) maxHeldKeys=\(maxHeldSpeedKeys) cost=\(ledger.estimatedSpent-initial) reply=\(model.messages.last?.text ?? "")")
        if !passed { throw Failure.notCompleted }
    }
}
