import AppKit
import QuartzCore

/// Explicit end-to-end check. Only windows of the owned child can be moved; the live variant sends
/// two fixed test sentences to TTS. Screen pixels and microphone data never leave the Mac.
@MainActor
enum GuideSmoke {
    enum Failure: Error { case environment, fixture, verification, timeout }

    private static func directory(_ id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko-guide-" + id.uuidString, isDirectory: true)
    }
    private static func mark(_ tag: String, _ folder: URL) { try? Data().write(to: folder.appendingPathComponent(tag), options: .atomic) }
    private static func has(_ tag: String, _ folder: URL) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(tag).path) }

    static func run(arguments: [String]) async -> Int32 {
        if let child = arguments.firstIndex(of: "cover"), arguments.count > child + 1, let id = UUID(uuidString: arguments[child + 1]) {
            return await cover(directory(id))
        }
        let live = arguments.contains("voice")
        var report: [String: Any] = ["passed": false, "networkTTS": live]
        do {
            guard !DesktopPermissions.screenLocked, DesktopPermissions.screenGranted, DesktopPermissions.accessibilityGranted,
                  let screen = NSScreen.main, let executable = Bundle.main.executableURL else { throw Failure.environment }
            let folder = directory(UUID())
            let id = String(folder.lastPathComponent.dropFirst("Doppiko-guide-".count))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let previous = NSWorkspace.shared.frontmostApplication
            NSApp.setActivationPolicy(.accessory)
            let child = Process()
            child.executableURL = executable
            child.arguments = ["--guide-check", "cover", id]
            child.standardOutput = FileHandle.nullDevice
            defer {
                if child.isRunning { child.terminate(); child.waitUntilExit() }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() { _ = previous?.activate(options: []) }
                report["fixtureEvents"] = ["ready", "show", "shown", "moved", "minimized", "restored"].filter { has($0, folder) }
            }
            report["stage"] = "start owned fixture"
            try child.run()
            try await wait(for: "ready", in: folder)
            let idData = try Data(contentsOf: folder.appendingPathComponent("source"))
            guard let sourceID = UInt32(String(decoding: idData, as: UTF8.self)),
                  let sourceFrame = try GuideWindow.list(excluding: []).first(where: { $0.id == sourceID && $0.pid == child.processIdentifier })?.bounds,
                  sourceFrame.width >= 500, sourceFrame.height >= 250 else { throw Failure.fixture }
            let desktop = DesktopController()
            desktop.beginTask()
            defer { desktop.stop(restoreDesktop: false) }
            let display = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            report["stage"] = "capture source"
            let snapshot = try desktop.capture(includePointing: false, on: display)
            let phrases = ["Слева видна синяя часть изображения.", "Справа находится золотистая панель."]
            func row(_ localX: CGFloat, _ index: Int) -> [String: Any] {
                let global = CGPoint(x: sourceFrame.minX + localX, y: sourceFrame.maxY - 130)
                let x = (global.x - snapshot.displayBounds.minX) * CGFloat(snapshot.width) / snapshot.displayBounds.width
                let y = (global.y - snapshot.displayBounds.minY) * CGFloat(snapshot.height) / snapshot.displayBounds.height
                return ["action": "point", "x": x, "y": y, "text": index == 0 ? "Слева" : "Справа", "say": phrases[index],
                        "card": ["detail": phrases[index], "images": [["x": x - 54, "y": y - 42, "width": 108, "height": 84]]]]
            }
            let plan = try GuidePlan(action: ["action": "batch", "actions": [row(125, 0), row(350, 1)]], snapshot: snapshot)
            guard let stack = snapshot.guideWindows, plan.stops.allSatisfy({ stop in
                stack.first(where: { $0.layer == 0 && $0.bounds.contains(stop.point) })?.id == sourceID
            }) else { throw Failure.fixture }
            var waves: [String: Data] = [:], starts = 0
            let ledger = BudgetLedger(taskCeiling: 0.025)
            let costBefore = ledger.estimatedSpent
            let client = OpenAIClient(ledger: ledger)
            let render: GuideSession.Render?
            if live {
                guard KeychainStore.containsKey() else { throw Failure.environment }
                render = { phrase in
                    let wave = try await client.speech(text: phrase, voice: "marin")
                    waves[phrase] = wave
                    return wave
                }
            } else { render = nil }
            var candidates: [UInt32] = [], events: [String] = []
            defer { report["visibility"] = events }
            defer { report["coverCandidates"] = candidates }
            var audioError: Error?
            let began = ProcessInfo.processInfo.systemUptime
            var firstCard = false, lastCard = false
            let cardWatch = Task { @MainActor in
                while !Task.isCancelled {
                    if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "DoppikoGuideCard" && $0.isVisible }) {
                        if !firstCard {
                            firstCard = true
                            mark("show", folder)
                        } else if window.title == plan.stops[1].title {
                            lastCard = true
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
            defer { cardWatch.cancel() }
            report["stage"] = "present two subjects"
            try await desktop.presentGuide(plan, snapshot: snapshot, render: render, validate: {
                guard ProcessInfo.processInfo.systemUptime - began < 70 else { throw Failure.timeout }
            }, speaking: { active in if active { starts += 1 } }, audioFailure: { audioError = $0 },
               mayUncover: { window in
                   if !candidates.contains(window.id) { candidates.append(window.id) }
                   return window.pid == child.processIdentifier && window.id != sourceID
               }, didInspect: { subject, state in
                   let label: String
                   switch state {
                   case .visible: label = "visible"
                   case .changed:
                       let stack = (try? GuideWindow.list(excluding: GuideWindow.excludedPanels())) ?? []
                       let top = stack.first { $0.layer == 0 && $0.bounds.contains(plan.stops[subject].point) }
                       label = top?.id == sourceID ? "changed/source" : (top?.pid == child.processIdentifier ? "changed/fixture" : "changed/other")
                   case .covered(let window, _): label = "cover-" + String(window.id)
                   }
                   let event = String(subject) + " " + label
                   if events.last != event, events.count < 48 { events.append(event) }
               })
            cardWatch.cancel()
            report["stage"] = "restore covering window"
            report["fixtureReady"] = has("ready", folder)
            report["coverRequested"] = has("show", folder)
            report["sawMinimize"] = has("minimized", folder)
            mark("finished", folder)
            try await wait(for: "restored", in: folder)
            report["cardAppeared"] = firstCard
            report["secondCardNearSubject"] = lastCard
            report["coverRecovery"] = has("moved", folder) ? "moved and restored" : "minimized and restored"
            report["audioStartsIncludingResume"] = starts
            report["estimatedUSD"] = max(0, ledger.estimatedSpent - costBefore)
            if let audioError { throw audioError }
            if live {
                let track = try GuideNarration(waves: phrases.compactMap { waves[$0] })
                let samples = track.pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
                let boundary = track.startFrames[1]
                guard let last = samples[..<boundary].lastIndex(where: { abs(Int($0)) > 90 }),
                      let first = samples[boundary...].firstIndex(where: { abs(Int($0)) > 90 }) else { throw Failure.verification }
                let gap = Double(first - last - 1) / 24
                report["quietAtJoinMS"] = gap
                guard gap <= 60.1, starts >= 2 else { throw Failure.verification }
            }
            guard firstCard, lastCard, has("moved", folder) || has("minimized", folder), !NSApp.windows.contains(where: { $0.identifier?.rawValue == "DoppikoGuideCard" && $0.isVisible }) else {
                throw Failure.verification
            }
            report["passed"] = true
        } catch { report["failure"] = String(describing: error) }
        if let json = try? JSONSerialization.data(withJSONObject: report, options: .sortedKeys) {
            print("GUIDE_CHECK " + String(decoding: json, as: UTF8.self))
        }
        return report["passed"] as? Bool == true ? 0 : 1
    }

    private static func wait(for tag: String, in folder: URL) async throws {
        let end = Date().addingTimeInterval(8)
        while !has(tag, folder) {
            guard Date() < end else { throw Failure.timeout }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
    private static func cover(_ folder: URL) async -> Int32 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: folder.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let screen = NSScreen.main else { return 1 }
        NSApp.setActivationPolicy(.regular)
        let fixture = NSWindow(contentRect: CGRect(x: screen.frame.midX - 255, y: screen.frame.midY - 130, width: 510, height: 260),
                               styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        fixture.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .stationary, .ignoresCycle]
        fixture.isReleasedWhenClosed = false
        fixture.title = "Doppiko · Presentation check"
        fixture.backgroundColor = NSColor(srgbRed: 0.12, green: 0.27, blue: 0.38, alpha: 1)
        let block = NSView(frame: CGRect(x: 270, y: 20, width: 190, height: 220))
        block.wantsLayer = true
        block.layer?.backgroundColor = NSColor(srgbRed: 0.77, green: 0.60, blue: 0.31, alpha: 1).cgColor
        fixture.contentView?.addSubview(block)
        fixture.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        fixture.orderFrontRegardless()
        defer { fixture.orderOut(nil); fixture.close() }
        CATransaction.flush()
        try? await Task.sleep(for: .milliseconds(650))
        try? Data(String(fixture.windowNumber).utf8).write(to: folder.appendingPathComponent("source"), options: .atomic)
        let window = NSWindow(contentRect: CGRect(x: screen.frame.midX - 245, y: screen.frame.midY - 122, width: 225, height: 246),
                              styleMask: [.titled, .miniaturizable, .closable, .resizable], backing: .buffered, defer: false)
        window.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .stationary, .ignoresCycle]
        window.title = "Doppiko · Cover fixture"
        window.backgroundColor = .white
        window.isReleasedWhenClosed = false
        mark("ready", folder)
        let initialFrame = window.frame
        var shown = false, minimized = false, moved = false
        let deadline = Date().addingTimeInterval(85)
        while Date() < deadline {
            if has("show", folder), !shown {
                shown = true
                fixture.addChildWindow(window, ordered: .above)
                window.orderFrontRegardless()
                CATransaction.flush()
                mark("shown", folder)
            }
            if window.isMiniaturized, !minimized { minimized = true; mark("minimized", folder) }
            let displaced = hypot(window.frame.minX - initialFrame.minX, window.frame.minY - initialFrame.minY) > 3
            if shown, !window.isMiniaturized, displaced, !moved { moved = true; mark("moved", folder) }
            if has("finished", folder), moved || minimized, !window.isMiniaturized, !displaced { mark("restored", folder); break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        window.orderOut(nil); window.close()
        return 0
    }
}
