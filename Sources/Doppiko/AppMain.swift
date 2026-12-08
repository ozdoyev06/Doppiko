import AppKit
import Carbon
import Combine
import CoreGraphics
import QuartzCore
import SwiftUI

@main
struct DoppikoMain {
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        if arguments.dropFirst().contains("--help") || arguments.dropFirst().contains("-h") {
            print(DoppikoCommandLine.help)
            return
        }
        if let error = DoppikoCommandLine.validationError(arguments: arguments) {
            FileHandle.standardError.write(Data((error + "\n").utf8))
            exit(64)
        }
        let app = NSApplication.shared
        if arguments.contains("--cua-driver-check") {
            Task { @MainActor in
                let driver = CuaDriver()
                do {
                    let grants = try await driver.call(.permissions, [:])["structuredContent"] as? CuaDriver.Object
                    let display = try await driver.call(.display, [:])["structuredContent"] as? CuaDriver.Object
                    let matches = grants?["accessibility"] as? Bool == DesktopPermissions.accessibilityGranted
                        && grants?["screen_recording"] as? Bool == DesktopPermissions.screenGranted
                    let source = grants?["source"] as? CuaDriver.Object
                    let passed = matches && source?["attribution"] as? String == "host" && display != nil
                    let report: CuaDriver.Object = ["passed": passed, "hostGrantsMatch": matches,
                        "accessibility": grants?["accessibility"] ?? false, "screenRecording": grants?["screen_recording"] ?? false,
                        "display": display ?? [:], "screenLocked": DesktopPermissions.screenLocked]
                    let json = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
                    print("CUA_DRIVER_CHECK " + String(decoding: json, as: UTF8.self))
                    driver.stop()
                    exit(passed ? 0 : 1)
                } catch {
                    print("CUA_DRIVER_CHECK " + error.localizedDescription)
                    driver.stop()
                    exit(1)
                }
            }
            app.run(); return
        }
        if let index = arguments.firstIndex(of: "--assistant-pointer-check") {
            let path = arguments.count > index + 1 ? arguments[index + 1] : NSTemporaryDirectory() + "Doppiko-pointer-check.json"
            Task { @MainActor in let code = await AssistantPointerSmoke.run(reportURL: URL(fileURLWithPath: path)); exit(code) }
            app.run(); return
        }
        if arguments.contains("--computer-use-smoke") {
            Task { @MainActor in let code = await ComputerUseSmoke.run(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--guide-check") {
            Task { @MainActor in exit(await GuideSmoke.run(arguments: arguments)) }
            app.run(); return
        }
        if arguments.contains("--speech-output-check") {
            Task { @MainActor in
                let report = await StreamedSpeechPlayer.runNativeRouteRecoveryCheck()
                if let data = try? JSONSerialization.data(withJSONObject: report, options: .sortedKeys),
                   let text = String(data: data, encoding: .utf8) { print("SPEECH_OUTPUT_CHECK " + text) }
                exit(report["passed"] as? Bool == true ? 0 : 1)
            }
            app.run(); return
        }
        if arguments.contains("--greeting-smoke") {
            Task { @MainActor in let code = await LiveAPISmoke.runGreeting(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--response-check") {
            Task { @MainActor in let code = await ResponseOfflineSmoke.run(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--file-check") {
            Task { @MainActor in let code = await FileAgentSmoke.run(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--motor-coast-check") {
            Task { @MainActor in let code = await MotorCoastPlayCheck.run(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--game-input-check") {
            Task { @MainActor in let code = await GameInputSmoke.run(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--microphone-check") {
            Task { @MainActor in let code = await MicrophoneSmoke.run(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--independent-input-check") {
            Task { @MainActor in let code = await IndependentInputSmoke.run(); exit(code) }
            app.run(); return
        }
        if let index = arguments.firstIndex(of: "--independent-input-fixture"), arguments.count > index + 1 {
            Task { @MainActor in IndependentInputSmoke.runFixture(marker: arguments[index + 1]) }
            app.run(); return
        }
        if arguments.contains("--multi-gesture-check") {
            Task { @MainActor in let code = await MultiGestureCaptureSmoke.run(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--edit-memory-smoke") {
            Task { @MainActor in let code = await EditMemorySmoke.run(); exit(code) }
            app.run(); return
        }
        if let index = arguments.firstIndex(of: "--edit-memory-fixture"), arguments.count > index + 1 {
            Task { @MainActor in EditMemorySmoke.runFixture(marker: arguments[index + 1]) }
            app.run(); return
        }
        if arguments.contains("--trail-capture-smoke") {
            Task { @MainActor in let code = await GestureTrailCaptureSmoke.run(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--trail-smoke") {
            Task { @MainActor in let code = await GestureTrailSmoke.run(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--vision-smoke") {
            Task { @MainActor in let code = await LiveAPISmoke.runVision(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--speech-transport-smoke") {
            Task { @MainActor in let code = await LiveAPISmoke.runSpeechTransport(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--canvas-smoke") {
            Task { @MainActor in let code = await LiveAPISmoke.runCanvas(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--screen-preview") || arguments.contains("--wallpaper-preview") {
            Task { @MainActor in
                let code = await DesktopIntegrationSmoke.runScreenPreview(reveal:arguments.contains("--wallpaper-preview"))
                exit(code)
            }
            app.run(); return
        }
        if arguments.contains("--wallpaper-smoke") {
            Task { @MainActor in let code = await DesktopIntegrationSmoke.runWallpaper(); exit(code) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--calculator-preview") {
            Task { @MainActor in let code = DesktopIntegrationSmoke.runPreview(); exit(code) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--audio-smoke") {
            Task { @MainActor in let code = await LiveAPISmoke.run(audioOnly: true); exit(code) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--gesture-capture-smoke") {
            Task { @MainActor in let code = await DesktopIntegrationSmoke.runGesture(offline: true); exit(code) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--driver-smoke") {
            Task { @MainActor in let code = await DesktopIntegrationSmoke.runDriver(); exit(code) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--gesture-smoke") {
            Task { @MainActor in let code = await DesktopIntegrationSmoke.runGesture(); exit(code) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--desktop-smoke") {
            Task { @MainActor in let code = await DesktopIntegrationSmoke.runDesktop(); exit(code) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--model-smoke") {
            Task { @MainActor in let code = await LiveAPISmoke.runModel(); exit(code) }
            app.run()
            return
        }
        if arguments.contains("--app-agent-smoke") {
            Task { @MainActor in let code = await LiveAPISmoke.runApplicationAgent(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--web-reader-smoke") {
            Task { @MainActor in let code = await LiveAPISmoke.runWebReader(); exit(code) }
            app.run(); return
        }
        if arguments.contains("--web-research-smoke") {
            Task { @MainActor in let code = await LiveAPISmoke.runWebResearch(); exit(code) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--api-smoke") {
            Task { @MainActor in
                let code = await LiveAPISmoke.run()
                exit(code)
            }
            app.run()
            return
        }
        var instanceGuard: GUIInstanceGuard?
        if !arguments.contains("--snapshot") {
            do {
                guard let acquired = try GUIInstanceGuard.acquire() else {
                    if !arguments.contains("--hotkey-launch") { GUIInstanceGuard.activateExisting() }
                    return
                }
                instanceGuard = acquired
            } catch {
                FileHandle.standardError.write(Data("Doppiko could not acquire its GUI instance lock.\n".utf8))
                exit(1)
            }
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime((delegate, instanceGuard)) { app.run() }
    }
}

final class CompanionPanel: NSPanel {
    var acceptsKeyboard = true
    override var canBecomeKey: Bool { acceptsKeyboard }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, acceptsKeyboard,
           event.locationInWindow.y < 84, !isKeyWindow {
            makeKey()
        }
        super.sendEvent(event)
    }
    // These panels have their own safe-area geometry. AppKit's ordinary
    // window constraint would push the top anchor below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// A temporary capture hide is not a new hover. A pointer already resting at
/// the top must leave and return before it can explicitly reopen the surface.
struct CompanionHoverReentryPolicy {
    private(set) var isSuppressed = false
    private var armed = false

    mutating func begin(pointerInside: Bool) {
        guard !isSuppressed else { return }
        isSuppressed = true
        armed = !pointerInside
    }
    mutating func consume(pointerInside: Bool) -> Bool {
        guard isSuppressed else { return false }
        guard pointerInside else { armed = true; return false }
        guard armed else { return false }
        reset()
        return true
    }
    mutating func reset() { isSuppressed = false; armed = false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model: AppModel
    let phoneBridge: MacPhoneBridge
    private var mainWindow: NSWindow!
    private var conversationPanel: CompanionPanel!
    private var companionHost: FirstMouseHostingView<TopCompanionView>!
    private var companionScreen: NSScreen?
    private var hoverTimer: Timer?
    private var hoverOpenTask: Task<Void, Never>?
    private var companionHovered = false
    private var lastCompanionHoverPoint: CGPoint?
    private var hiddenHoverReentry = CompanionHoverReentryPolicy()
    private var lastHiddenHoverPoint: CGPoint?
    private var companionPinned = false
    private var companionDismissalInProgress = false
    private var companionHasEnteredSinceReveal = false
    private var companionTargetExpanded = false
    private let companionMotion = CompanionMotionState()
    private var companionTransitionTimer: Timer?
    private var companionTransitionTargetFrame: CGRect?
    private var companionTransitionTargetSample: CompanionMotionSample?
    private var companionContentMounted = false
    private var companionTransitionFrameCount = 0
    private var companionRevealID = UUID()
    private var hoverOpenID = UUID()
    private weak var aboutPanel: NSWindow?
    private var addonAutomationActive = false
    private var hotkey: HotKeyController?
    private var keyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var escapeHeld = false
    private var modifierTimer: Timer?
    private var pushToTalkHeld = false
    private var pushToTalkSuppressed = false
    private var chordChangeRequiresRelease = false
    private var mainVisibilityIntent: UInt64 = 0
    private var companionVisibilityIntent: UInt64 = 0
    private var capturedMainIntent: UInt64 = 0
    private var capturedCompanionIntent: UInt64 = 0
    private var subscriptions = Set<AnyCancellable>()
    private var isSnapshot = false
    /// Native proofs inject their gesture state; physical controller clicks
    /// must not change the fixture while it verifies recording/consent UI.
    private var snapshotPressedMouseButtons = 0
    private let startedByHotkey: Bool
    private var screenCaptureDepth = 0
    private var screenCaptureRestoreAllowed = true
    private var screenCaptureHiddenWindows: [NSWindow] = []
    private var screenCaptureWasActive = false
    private var visualResultKeepsWindowsHidden = false

    override init() {
        isSnapshot = CommandLine.arguments.contains("--snapshot")
        startedByHotkey = CommandLine.arguments.contains("--hotkey-launch")
        model = AppModel(persistenceEnabled: !CommandLine.arguments.contains("--snapshot"))
        phoneBridge = MacPhoneBridge(model: model)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DoppikoFonts.register()
        NSApp.appearance = NSAppearance(named: .darkAqua)
        setupApplicationMenu()
        makeMainWindow()
        makeConversationPanel()
        if !isSnapshot {
            DistributedNotificationCenter.default().addObserver(self,
                selector: #selector(showExistingMainWindow(_:)),
                name: GUIInstanceGuard.showMainNotification, object: nil)
        }
        model.openKomekAddon = { [weak self] in
            guard let self else { return "Откройте раздел «Дополнения»." }
            self.model.page = .addons; self.showMain()
            let manager = AddonManager.shared; manager.refresh()
            if manager.installedURL != nil {
                manager.launch()
                return "Открываю Komek.AI. Камера и управление включаются кнопкой «Начать» в его окне."
            }
            return "Открыл раздел «Дополнения». Komek.AI скачивается и устанавливается отдельно."
        }
        if !isSnapshot {
            DistributedNotificationCenter.default().addObserver(self, selector:#selector(komekBecameReady(_:)),
                name:Notification.Name("ai.komek.headcontrol.ready"), object:"ai.komek.headcontrol")
        }
        model.prepareForDesktopAction = { [weak self] in
            self?.visualResultKeepsWindowsHidden = true
            self?.hoverOpenTask?.cancel()
            self?.mainVisibilityIntent &+= 1
            self?.mainWindow.orderOut(nil)
            self?.companionPinned = false
            self?.model.isConversationVisible = false
            self?.restoreCompactCompanion()
            self?.suppressHiddenCompanionHover()
        }
        model.prepareForScreenCapture = { [weak self] in
            self?.prepareWindowsForScreenCapture()
        }
        model.finishScreenCapture = { [weak self] restore in
            self?.finishWindowsAfterScreenCapture(restore: restore)
        }
        if !isSnapshot {
            phoneBridge.start()
            hotkey = HotKeyController { [weak self] in self?.toggleConversation() }
            modifierTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePushToTalk() }
            }
        }
        subscribe()
        updateStatusPanel(model.mode)
        if !isSnapshot {
            hoverTimer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateCompanionHover() }
            }
            RunLoop.main.add(hoverTimer!, forMode: .common)
        }
        if isSnapshot {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { _ in nil }
        } else {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, !DesktopInputOrigin.isOwnEvent(event) else { return event }
                self?.handleEscape()
                return nil
            }
        }
        if !isSnapshot {
            globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, !DesktopInputOrigin.isOwnEvent(event) else { return }
                Task { @MainActor in self?.handleEscape() }
            }
        }
        if model.showingOnboarding {
            showMain()
        } else if startedByHotkey {
            // The helper never queues a recording. Only the current physical
            // modifier state may start one after the runtime is ready.
            updatePushToTalk()
        } else if isSnapshot || !model.isKeyConfigured || !model.permissionsReady {
            if !model.isKeyConfigured || !model.permissionsReady { model.page = .settings }
            showMain()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screenConfigurationChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if !isSnapshot {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityPresentationChanged),
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        }
        if !isSnapshot {
            Task { @MainActor [weak self] in self?.model.synchronizeHotkeyLauncher() }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > index + 1 {
            Task { await takeSnapshots(to: URL(fileURLWithPath: CommandLine.arguments[index + 1])) }
        }
    }

    private func makeMainWindow() {
        mainWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 640), styleMask: [.titled, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        mainWindow.title = "Doppiko"
        mainWindow.titlebarAppearsTransparent = true
        mainWindow.titleVisibility = .hidden
        mainWindow.standardWindowButton(.closeButton)?.isHidden = false
        mainWindow.isReleasedWhenClosed = false
        mainWindow.ignoresMouseEvents = isSnapshot
        mainWindow.minSize = NSSize(width: 700, height: 560)
        mainWindow.backgroundColor = NSColor(white: 0.08, alpha: 1)
        mainWindow.appearance = NSAppearance(named: .darkAqua)
        mainWindow.delegate = self
        mainWindow.center()
        if !isSnapshot { mainWindow.setFrameAutosaveName("DoppikoMainWindowMinimal") }
        mainWindow.contentView = FirstMouseHostingView(rootView: MainView(model: model, phoneBridge: phoneBridge, openConversation: { [weak self] in self?.mainWindow.orderOut(nil); self?.showConversation() }, showGuide: { [weak self] in self?.showGuide() }, previewVoice: { [weak self] in self?.previewVoice() }))
    }

    private func interactionScreen(at suppliedPoint: CGPoint? = nil) -> NSScreen? {
        if isSnapshot, suppliedPoint == nil { return companionScreen ?? NSScreen.main }
        let point = suppliedPoint ?? NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(point) })
            ?? NSScreen.screens.first(where: { CompanionGeometry.containsInclusive(point, in: $0.frame) })
            ?? NSScreen.main
    }

    private func companionFrame(expanded: Bool, mode: CompanionMode? = nil) -> NSRect {
        let screen = companionScreen ?? interactionScreen()
        let frame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return CompanionGeometry.frame(screenFrame: frame, visibleFrame: screen?.visibleFrame ?? frame,
                                       safeAreaTop: screen?.safeAreaInsets.top ?? 0,
                                       expanded: expanded, busy: companionHasActivity(mode: mode),
                                       menuBarHeight: NSStatusBar.system.thickness)
    }

    private func companionHasActivity(mode: CompanionMode? = nil) -> Bool {
        (mode ?? model.mode) != .idle || model.speechIsPlaying || model.pendingApproval != nil
    }

    private var suppressVoicePreviewCompanion: Bool {
        model.isPreviewingVoice && (model.showingOnboarding || model.page == .settings)
    }

    private func companionView(expanded: Bool? = nil) -> TopCompanionView {
        TopCompanionView(model: model, expanded: expanded ?? model.isConversationVisible, focusInput: companionPinned,
                         close: { [weak self] in self?.hideConversation() },
                         showMain: { [weak self] in self?.showMain() },
                         open: { [weak self] in self?.showConversation() },
                         contentSize: companionFrame(expanded: true).size,
                         menuBarHeight: CompanionGeometry.handleHeight(safeAreaTop: companionScreen?.safeAreaInsets.top ?? 0,
                                                                       menuBarHeight: NSStatusBar.system.thickness),
                         motion: companionMotion, keepsContentMounted: companionContentMounted)
    }

    private func makeConversationPanel() {
        companionScreen = interactionScreen()
        conversationPanel = CompanionPanel(contentRect: companionFrame(expanded: false),
                                            styleMask: [.borderless, .nonactivatingPanel],
                                            backing: .buffered, defer: false)
        configureFloating(conversationPanel)
        // A centred surface inside the menu bar, not a trailing NSStatusItem.
        conversationPanel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        conversationPanel.acceptsKeyboard = false
        conversationPanel.ignoresMouseEvents = isSnapshot
        conversationPanel.isMovable = false
        conversationPanel.delegate = self
        companionHost = FirstMouseHostingView(rootView: companionView())
        companionHost.sizingOptions = []
        conversationPanel.contentView = companionHost
        conversationPanel.identifier = NSUserInterfaceItemIdentifier("DoppikoCompanion")
    }

    private func updateStatusPanel(_ mode: CompanionMode) {
        if mode == .idle { visualResultKeepsWindowsHidden = false }
        // Voice selection belongs to the setup/settings surface. A preview is
        // not an assistant reply and must not order or expand another panel.
        guard !suppressVoicePreviewCompanion, screenCaptureDepth == 0 else { return }
        renderCompanion(mode: mode)
        if !companionHovered { scheduleCompanionCollapse() }
    }

    private var workspaceInFront: Bool { !isSnapshot && mainWindow?.isKeyWindow == true && mainWindow?.isVisible == true }

    private func renderCompanion(expanded requested: Bool? = nil, mode: CompanionMode? = nil, animated: Bool = true) {
        if workspaceInFront { conversationPanel.orderOut(nil); return }
        // Logical bounds can change beneath a stationary pointer. Force one
        // fresh hit test after mode, visibility, display or motion changes.
        lastCompanionHoverPoint = nil
        lastHiddenHoverPoint = nil
        guard !suppressVoicePreviewCompanion, screenCaptureDepth == 0 else { return }
        // Background work suppresses expanded UI, not its compact status.
        // Actual pixel capture remains the only temporary full hide.
        let expanded = !visualResultKeepsWindowsHidden && (requested ?? model.isConversationVisible)
        if expanded != companionTargetExpanded {
            companionTargetExpanded = expanded
            companionRevealID = UUID()
            if expanded {
                // Keyboard opening is allowed to remain outside the pointer
                // until its first real enter/leave. Hover/click reveals arm it.
                companionHasEnteredSinceReveal = companionHovered
                    || (!isSnapshot && companionContainsPointer(NSEvent.mouseLocation, expanded: true))
            }
        }
        conversationPanel.acceptsKeyboard = expanded
        let target = companionFrame(expanded: expanded, mode: mode)
        let targetSample = CompanionMotionSample(reveal: expanded ? 1 : 0, activity: companionHasActivity(mode: mode) ? 1 : 0)
        if companionTransitionTimer != nil, companionTransitionTargetFrame == target,
           companionTransitionTargetSample == targetSample {
            companionHost.rootView = companionView(expanded: expanded)
            return
        }
        stopCompanionTransition()
        let startFrame = conversationPanel.frame, startSample = companionMotion.sample
        let reduced = model.reducedMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = (expanded ? 0.42 : 0.30) * model.motionDurationScale
        let animate = animated && !reduced && duration > 0 && conversationPanel.isVisible
            && (startFrame != target || startSample != targetSample)
        companionContentMounted = expanded || (animate && startSample.reveal > 0)
        companionHost.rootView = companionView(expanded: expanded)
        conversationPanel.alphaValue = 1
        guard animate else {
            conversationPanel.setFrame(target, display: true)
            companionMotion.sample = targetSample
            companionContentMounted = expanded
            companionHost.rootView = companionView(expanded: expanded)
            if !conversationPanel.isVisible { conversationPanel.orderFrontRegardless() }
            return
        }
        companionTransitionTargetFrame = target
        companionTransitionTargetSample = targetSample
        var previousTick = CACurrentMediaTime()
        var elapsed: CFTimeInterval = 0
        // One bounded 60 Hz clock drives both native bounds and the liquid
        // path. It is invalidated at rest, on reversal and before capture.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, timer === self.companionTransitionTimer else { timer.invalidate(); return }
                let now = CACurrentMediaTime()
                // Expensive window composition or an interrupted run loop should
                // not skip the entire silhouette change on the next frame.
                elapsed += min(max(0, now - previousTick), 1.0 / 24)
                previousTick = now
                let raw = CGFloat(min(1, max(0, elapsed / duration)))
                let eased = CompanionGeometry.liquidEase(raw)
                let frame = CompanionGeometry.interpolate(startFrame, target, progress: eased)
                self.conversationPanel.setFrame(frame, display: raw >= 1)
                self.companionMotion.sample = CompanionMotionSample(
                    reveal: startSample.reveal + (targetSample.reveal - startSample.reveal) * eased,
                    activity: startSample.activity + (targetSample.activity - startSample.activity) * eased)
                self.companionTransitionFrameCount += 1
                if raw >= 1 {
                    self.stopCompanionTransition()
                    self.companionContentMounted = expanded
                    self.companionHost.rootView = self.companionView(expanded: expanded)
                }
            }
        }
        companionTransitionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopCompanionTransition() {
        companionTransitionTimer?.invalidate()
        companionTransitionTimer = nil
        companionTransitionTargetFrame = nil
        companionTransitionTargetSample = nil
    }

    private func settleCompanionTransition(expanded: Bool? = nil) {
        stopCompanionTransition()
        if let expanded, expanded != companionTargetExpanded {
            companionTargetExpanded = expanded
            companionRevealID = UUID()
            lastCompanionHoverPoint = nil
        }
        companionContentMounted = companionTargetExpanded
        conversationPanel.setFrame(companionFrame(expanded: companionTargetExpanded), display: false)
        companionMotion.sample = CompanionMotionSample(reveal: companionTargetExpanded ? 1 : 0,
                                                       activity: companionHasActivity() ? 1 : 0)
        companionHost.rootView = companionView(expanded: companionTargetExpanded)
    }

    private func restoreCompactCompanion() {
        settleCompanionTransition(expanded: false)
        conversationPanel.acceptsKeyboard = false
        conversationPanel.alphaValue = 1
        conversationPanel.orderFront(nil)
    }

    private func updateCompanionHover() {
        if workspaceInFront { return }
        guard !model.showingOnboarding, !suppressVoicePreviewCompanion,
              screenCaptureDepth == 0 else {
            companionHovered = false
            lastCompanionHoverPoint = nil
            hoverOpenTask?.cancel()
            return
        }
        let point = NSEvent.mouseLocation
        if processHiddenCompanionHover(at: point) { return }
        guard !visualResultKeepsWindowsHidden, conversationPanel.isVisible else {
            companionHovered = false
            lastCompanionHoverPoint = nil
            hoverOpenTask?.cancel()
            return
        }
        if lastCompanionHoverPoint == point {
            // Dragging and IME composition may have postponed a leave. Retry
            // only that cheap eligibility check, without screen/UI queries.
            if !companionHovered,
               model.isConversationVisible, companionHasEnteredSinceReveal {
                scheduleCompanionCollapse()
            }
            return
        }
        if !companionTargetExpanded, !model.isBusy, !model.speechIsPlaying, !companionPinned, let screen = interactionScreen(at: point),
           !sameDisplay(screen, companionScreen) {
            companionScreen = screen
            companionHovered = false
            renderCompanion(expanded: false, animated: false)
        }
        lastCompanionHoverPoint = point
        // The target bounds prevent a shrinking window's old rectangle from
        // immediately reopening it. The activation band includes the top edge.
        let inside = companionContainsPointer(point, expanded: companionTargetExpanded)
        guard inside != companionHovered else {
            if !inside { scheduleCompanionCollapse() }
            return
        }
        companionHovered = inside
        companionHoverChanged(inside)
    }

    private func companionContainsPointer(_ point: CGPoint, expanded: Bool) -> Bool {
        guard let screen = companionScreen ?? interactionScreen(at: point) else { return false }
        let frame = screen.frame, visible = screen.visibleFrame
        let inset = screen.safeAreaInsets.top, menuHeight = NSStatusBar.system.thickness
        let panel = CompanionGeometry.frame(screenFrame: frame, visibleFrame: visible, safeAreaTop: inset,
                                             expanded: expanded, busy: companionHasActivity(), menuBarHeight: menuHeight)
        return CompanionGeometry.containsPointer(point, panelFrame: panel, screenFrame: frame,
                                                  visibleFrame: visible, safeAreaTop: inset, menuBarHeight: menuHeight)
    }

    private func activationBandContains(_ point: CGPoint, on screen: NSScreen) -> Bool {
        CompanionGeometry.containsInclusive(point, in: CompanionGeometry.activationRect(
            screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top, menuBarHeight: NSStatusBar.system.thickness))
    }

    private func suppressHiddenCompanionHover(at suppliedPoint: CGPoint? = nil) {
        lastCompanionHoverPoint = nil
        if hiddenHoverReentry.isSuppressed {
            // Keep an exit observed between capture rounds. Re-read the next
            // position in case entry happened during the synchronous capture.
            lastHiddenHoverPoint = nil
            return
        }
        let point = suppliedPoint ?? NSEvent.mouseLocation
        let screen = interactionScreen(at: point) ?? companionScreen
        hiddenHoverReentry.begin(pointerInside: screen.map { activationBandContains(point, on: $0) } ?? true)
        lastHiddenHoverPoint = point
    }

    /// Returns true when the hidden-surface gate consumed this poll. Identical
    /// positions are cheap: no display, status-bar or geometry queries at rest.
    private func processHiddenCompanionHover(at point: CGPoint) -> Bool {
        guard hiddenHoverReentry.isSuppressed else { return false }
        guard point != lastHiddenHoverPoint else { return true }
        lastHiddenHoverPoint = point
        guard let screen = interactionScreen(at: point) ?? companionScreen else { return true }
        let inside = activationBandContains(point, on: screen)
        if hiddenHoverReentry.consume(pointerInside: inside) {
            companionScreen = screen
            visualResultKeepsWindowsHidden = false
            model.noteUserInterfaceOpened()
            companionPinned = false
            // Establish the small native surface first so its explicit reveal
            // still animates instead of ordering a full-size window instantly.
            renderCompanion(expanded: false, animated: false)
            companionHovered = true
            companionHasEnteredSinceReveal = true
            if model.isConversationVisible { presentConversation() }
            else { model.isConversationVisible = true }
            return true
        }
        return visualResultKeepsWindowsHidden || !conversationPanel.isVisible || inside
    }

    private func sameDisplay(_ lhs: NSScreen, _ rhs: NSScreen?) -> Bool {
        guard let rhs else { return false }
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return lhs.deviceDescription[key] as? NSNumber == rhs.deviceDescription[key] as? NSNumber
    }

    private func companionHoverChanged(_ inside: Bool) {
        hoverOpenTask?.cancel()
        hoverOpenTask = nil
        hoverOpenID = UUID()
        if inside {
            companionHasEnteredSinceReveal = true
            guard !model.showingOnboarding, !suppressVoicePreviewCompanion,
                  !model.isConversationVisible else { return }
            let openID = hoverOpenID
            hoverOpenTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(90))
                guard let self else { return }
                defer { if self.hoverOpenID == openID { self.hoverOpenTask = nil } }
                guard !Task.isCancelled, self.hoverOpenID == openID, self.companionHovered,
                      !self.model.showingOnboarding,
                      !self.suppressVoicePreviewCompanion,
                      self.screenCaptureDepth == 0, !self.visualResultKeepsWindowsHidden else { return }
                // Hover reveals the input without activating the app or
                // becoming key. A click or keyboard shortcut opts into typing.
                self.companionPinned = false
                self.model.isConversationVisible = true
            }
        } else {
            scheduleCompanionCollapse()
        }
    }

    private func canCollapseCompanion(allowUnentered: Bool = false) -> Bool {
        guard !companionDismissalInProgress, !model.showingOnboarding, screenCaptureDepth == 0, !visualResultKeepsWindowsHidden,
              model.isConversationVisible, !companionHovered,
              companionHasEnteredSinceReveal || allowUnentered,
              (isSnapshot ? snapshotPressedMouseButtons : NSEvent.pressedMouseButtons) == 0 else { return false }
        if lastCompanionHoverPoint == nil, !isSnapshot,
           companionContainsPointer(NSEvent.mouseLocation, expanded: true) { return false }
        if let editor = conversationPanel.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        return true
    }

    private func scheduleCompanionCollapse(allowUnentered: Bool = false) {
        guard canCollapseCompanion(allowUnentered: allowUnentered) else { return }
        // Leaving is immediate. Queueing a second main-actor job here lets a
        // mode/render update invalidate an otherwise eligible close. The
        // native surface still animates; work, drafts and consent are retained.
        hideConversation()
    }

    /// Remove only Doppiko's interactive UI and HUD. Cursor, live gesture and
    /// drawing feedback have their own capture lifecycle in DesktopController.
    private func prepareWindowsForScreenCapture() {
        screenCaptureDepth += 1
        guard screenCaptureDepth == 1 else { return }
        settleCompanionTransition()
        screenCaptureRestoreAllowed = true
        screenCaptureWasActive = NSApp.isActive
        capturedMainIntent = mainVisibilityIntent
        capturedCompanionIntent = companionVisibilityIntent
        hoverOpenTask?.cancel()
        let windows: [NSWindow?] = isSnapshot ? [mainWindow, conversationPanel] : [mainWindow]
        screenCaptureHiddenWindows = windows.compactMap { $0 }.filter { $0.isVisible && !$0.isMiniaturized }
        screenCaptureHiddenWindows.forEach { $0.orderOut(nil) }
        CATransaction.flush()
    }

    private func finishWindowsAfterScreenCapture(restore: Bool) {
        guard screenCaptureDepth > 0 else { return }
        screenCaptureRestoreAllowed = screenCaptureRestoreAllowed && restore
        screenCaptureDepth -= 1
        guard screenCaptureDepth == 0 else { return }
        let windows = screenCaptureHiddenWindows
        screenCaptureHiddenWindows = []
        let backgroundVoice = model.backgroundVoiceOperation && model.pendingApproval == nil
        guard screenCaptureRestoreAllowed && !backgroundVoice else {
            visualResultKeepsWindowsHidden = model.isBusy
            // Keep the visibility state aligned with the hidden compact panel,
            // so the next explicit Option-Space reopens it on the first press.
            model.isConversationVisible = false
            mainVisibilityIntent &+= 1
            mainWindow.orderOut(nil)
            restoreCompactCompanion()
            suppressHiddenCompanionHover()
            return
        }
        visualResultKeepsWindowsHidden = false
        for window in windows where !window.isMiniaturized {
            if window === mainWindow, capturedMainIntent != mainVisibilityIntent { continue }
            if window === conversationPanel {
                // Visibility may change while a capture lease is active. Use
                // current intent, never resurrect the saved expanded popup.
                if capturedCompanionIntent != companionVisibilityIntent {
                    companionPinned = false
                }
                settleCompanionTransition(expanded: model.isConversationVisible)
            }
            window.alphaValue = 1
            if window === mainWindow && (!screenCaptureWasActive || !NSApp.isActive) {
                window.orderBack(nil)
            } else {
                // Ordering restores visibility without activation, keyboard
                // focus, or a second reveal animation between model steps.
                window.orderFront(nil)
            }
        }
    }

    private func configureFloating(_ panel: NSPanel) {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.level = model.alwaysOnTop ? .floating : .normal
        panel.animationBehavior = .none
    }

    private func subscribe() {
        model.$shortcutEnabled.removeDuplicates().sink { [weak self] enabled in
            guard let self else { return }
            self.hotkey?.setEnabled(enabled)
            if !enabled {
                self.pushToTalkSuppressed = true
                self.pushToTalkHeld = false
                if self.model.mode == .listening { self.model.stop() }
            }
        }.store(in: &subscriptions)
        model.$isConversationVisible.removeDuplicates().sink { [weak self] visible in
            guard let self else { return }
            self.companionVisibilityIntent &+= 1
            if visible { self.presentConversation() }
            else { self.dismissConversation() }
        }.store(in: &subscriptions)
        model.$messages.map { $0.last }.removeDuplicates { $0?.id == $1?.id }.dropFirst().sink { [weak self] message in
            guard let self, message?.role == .user else { return }
            // Establish follow intent at the actual message event, before
            // rendering it. A later SwiftUI onChange must never override a
            // newer manual scroll while processing an older user message.
            self.resumeTranscriptFollowing(in: self.mainWindow, source: "user_message")
            self.resumeTranscriptFollowing(in: self.conversationPanel, source: "user_message")
        }.store(in: &subscriptions)
        model.$activationChord.removeDuplicates().dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.chordChangeRequiresRelease = true
            self.pushToTalkSuppressed = true
            self.pushToTalkHeld = false
            if self.model.mode == .listening { self.model.stop() }
        }.store(in: &subscriptions)
        model.$mode.removeDuplicates().sink { [weak self] mode in
            guard let self else { return }
            let active = mode == .working
            if active != self.addonAutomationActive {
                self.addonAutomationActive = active
                self.postKomekAutomation(active)
            }
            self.updateStatusPanel(mode)
        }.store(in: &subscriptions)
        model.$speechIsPlaying.removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.model.mode == .idle else { return }
                self.renderCompanion()
            }
        }.store(in: &subscriptions)
        model.$profile.map(\.language).removeDuplicates().dropFirst().sink { [weak self] language in
            self?.setupApplicationMenu(language: language)
        }.store(in: &subscriptions)
        model.$profile.map(\.motion).removeDuplicates().dropFirst().sink { [weak self] _ in
            // Published emits before the profile assignment; render once the
            // new motion preference is visible, not on every name keystroke.
            DispatchQueue.main.async { [weak self] in self?.renderCompanion(animated: false) }
        }.store(in: &subscriptions)
        model.$showingOnboarding.removeDuplicates().dropFirst().sink { [weak self] showing in
            guard let self, !self.isSnapshot else { return }
            self.pushToTalkSuppressed = true
            self.pushToTalkHeld = false
            self.hoverOpenTask?.cancel()
            if showing {
                if self.model.mode == .listening { self.model.stop() }
                self.showMain()
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.model.showingOnboarding else { return }
                    self.mainVisibilityIntent &+= 1
                    self.mainWindow.orderOut(nil)
                    self.showConversation()
                }
            }
        }.store(in: &subscriptions)
        model.$pendingApproval.removeDuplicates().dropFirst().sink { [weak self] pending in
            if pending == nil {
                self?.scheduleCompanionCollapse(allowUnentered: true)
            }
        }.store(in: &subscriptions)
    }

    private func postKomekAutomation(_ active: Bool) {
        guard !isSnapshot else { return }
        let name = active ? "app.doppiko.desktop.automation-start" : "app.doppiko.desktop.automation-end"
        DistributedNotificationCenter.default().postNotificationName(Notification.Name(name),object:"app.doppiko.desktop",userInfo:nil,deliverImmediately:true)
    }

    @objc private func komekBecameReady(_ notification: Notification) {
        postKomekAutomation(model.mode == .working)
    }

    func showMain() {
        guard screenCaptureDepth == 0 else { return }
        model.noteUserInterfaceOpened()
        hiddenHoverReentry.reset(); lastHiddenHoverPoint = nil
        visualResultKeepsWindowsHidden = false
        mainVisibilityIntent &+= 1
        resumeTranscriptFollowing(in: mainWindow, source: "main_reveal")
        hideConversation()
        constrain(mainWindow)
        if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showConversation() {
        if workspaceInFront { return }
        guard screenCaptureDepth == 0 else { return }
        guard !model.showingOnboarding, !suppressVoicePreviewCompanion else { showMain(); return }
        model.noteUserInterfaceOpened()
        hiddenHoverReentry.reset(); lastHiddenHoverPoint = nil
        companionPinned = true
        if !model.isConversationVisible {
            // Explicit requests can move the companion to the user's screen;
            // merely crossing displays while hovering never moves the anchor.
            companionScreen = interactionScreen()
            model.isConversationVisible = true
        } else { presentConversation() }
        conversationPanel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func presentConversation() {
        if workspaceInFront { conversationPanel.orderOut(nil); return }
        guard screenCaptureDepth == 0 else { return }
        guard !model.showingOnboarding else { showMain(); return }
        guard !suppressVoicePreviewCompanion else { return }
        resumeTranscriptFollowing(in: conversationPanel, source: "companion_reveal")
        hiddenHoverReentry.reset(); lastHiddenHoverPoint = nil
        visualResultKeepsWindowsHidden = false
        renderCompanion(expanded: true)
        if companionPinned {
            conversationPanel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func hideConversation() {
        guard !companionDismissalInProgress else { return }
        companionDismissalInProgress = true
        defer { companionDismissalInProgress = false }
        companionPinned = false
        hoverOpenTask?.cancel()
        hoverOpenTask = nil
        hoverOpenID = UUID()
        if model.isConversationVisible { model.isConversationVisible = false }
        else { dismissConversation() }
    }

    private func dismissConversation() {
        // @Published emits before assigning its stored value. Resigning a key
        // panel can synchronously call its delegate while visibility is still
        // true, so nested leave handling must not mutate it again.
        let wasDismissing = companionDismissalInProgress
        companionDismissalInProgress = true
        defer { companionDismissalInProgress = wasDismissing }
        companionPinned = false
        if conversationPanel.isKeyWindow { conversationPanel.resignKey() }
        renderCompanion(expanded: false)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if workspaceInFront, notification.object as? NSWindow === mainWindow {
            hoverOpenTask?.cancel()
            hideConversation()
            conversationPanel.orderOut(nil)
        }
    }
    func windowDidResignKey(_ notification: Notification) {
        if !isSnapshot, notification.object as? NSWindow === mainWindow {
            DispatchQueue.main.async { [weak self] in self?.renderCompanion(expanded: false) }
        }
        guard !isSnapshot, screenCaptureDepth == 0, notification.object as? NSWindow === conversationPanel else { return }
        companionPinned = false
        scheduleCompanionCollapse(allowUnentered: true)
    }

    func toggleConversation() {
        guard !model.showingOnboarding, !suppressVoicePreviewCompanion else { showMain(); return }
        if model.isConversationVisible { hideConversation() } else { showConversation() }
    }

    func showGuide() {
        model.beginSetup()
        showMain()
    }

    private func previewVoice() { model.previewVoice() }

    private func handleEscape() {
        pushToTalkSuppressed = true
        model.stop()
        hideConversation()
    }

    private func constrain(_ window: NSWindow) {
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        if window.frame.width > frame.width || window.frame.height > frame.height {
            var rect = window.frame
            rect.size.width = min(rect.width, frame.width)
            rect.size.height = min(rect.height, frame.height)
            window.setFrame(rect, display: true)
        }
        window.setFrameOrigin(NSPoint(x: min(max(window.frame.minX, frame.minX), frame.maxX - window.frame.width), y: min(max(window.frame.minY, frame.minY), frame.maxY - window.frame.height)))
    }

    @objc private func screenConfigurationChanged() {
        constrain(mainWindow)
        if let current = companionScreen {
            let displayID = current.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            companionScreen = NSScreen.screens.first {
                $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber == displayID
            } ?? interactionScreen()
        }
        renderCompanion(animated: false)
    }

    @objc private func accessibilityPresentationChanged() {
        renderCompanion(animated: false)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === conversationPanel { hideConversation(); return false }
        if sender === mainWindow { mainVisibilityIntent &+= 1; sender.orderOut(nil); return false }
        if sender.styleMask.contains(.miniaturizable) { sender.miniaturize(nil) }
        else { sender.orderOut(nil) }
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain(); return true
    }

    @objc private func showExistingMainWindow(_ notification: Notification) {
        showMain()
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
        phoneBridge.stop()
        stopCompanionTransition()
        hotkey?.setEnabled(false)
        modifierTimer?.invalidate()
        hoverTimer?.invalidate()
        hoverOpenTask?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    private func updatePushToTalk() {
        let escapeDown = DesktopInputOrigin.physicalEscapeDown
        if escapeDown && !escapeHeld { handleEscape() }
        escapeHeld = escapeDown
        // Read the hardware state, excluding keyboard events posted by tools.
        let flags = CGEventSource.flagsState(.hidSystemState)
        if chordChangeRequiresRelease {
            guard !ActivationChord.anyModifierHeld(in: flags) else { return }
            chordChangeRequiresRelease = false
            pushToTalkSuppressed = false
        }
        let modifiersHeld = model.activationChord.isHeld(in: flags)
        if model.showingOnboarding {
            // Finishing setup while keys are held must not open a late mic.
            pushToTalkSuppressed = modifiersHeld
            pushToTalkHeld = false
            return
        }
        let held = model.shortcutEnabled && modifiersHeld
        if !modifiersHeld { pushToTalkSuppressed = false }
        guard held != pushToTalkHeld else { return }
        pushToTalkHeld = held
        if held && !pushToTalkSuppressed && !escapeDown {
            model.startListening(autoFinish: false, showConversation: false)
        } else if model.mode == .listening {
            if model.shortcutEnabled { model.finishListening() }
            else { model.stop() }
        }
    }

    private func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; return item
    }
    @objc private func menuConversation() { toggleConversation() }
    @objc private func menuMain() { model.page = .home; showMain() }
    @objc private func menuHistory() { model.page = .history; showMain() }
    @objc private func menuSettings() { model.page = .settings; showMain() }
    @objc private func menuSetup() { showGuide() }
    @objc private func menuMinimize() {
        if NSApp.keyWindow === conversationPanel { hideConversation(); return }
        let target: NSWindow? = NSApp.keyWindow ?? mainWindow
        guard let window = target else { return }
        if window === mainWindow { mainVisibilityIntent &+= 1 }
        if window.styleMask.contains(.miniaturizable) { window.miniaturize(nil) }
        else { window.orderOut(nil) }
    }
    @objc private func menuAbout() {
        let previousWindows = Set(NSApp.windows.map(\.windowNumber))
        NSApp.orderFrontStandardAboutPanel(nil)
        let panel = aboutPanel ?? NSApp.windows.first(where: { !previousWindows.contains($0.windowNumber) })
        panel?.styleMask.insert(.miniaturizable)
        panel?.standardWindowButton(.closeButton)?.isHidden = true
        aboutPanel = panel
    }
    @objc private func menuQuit() { NSApp.terminate(nil) }
    @objc private func menuNew() {
        guard !model.showingOnboarding else { showMain(); return }
        model.newConversation(); showConversation()
    }

    private func setupApplicationMenu(language: AppLanguage? = nil) {
        func t(_ en: String, _ ru: String) -> String { language?.text(en, ru) ?? model.ui(en, ru) }
        let mainMenu = NSMenu()
        let appItem = NSMenuItem(); mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "Doppiko"); appItem.submenu = appMenu
        appMenu.addItem(item(t("About Doppiko", "О Doppiko"), #selector(menuAbout), ""))
        appMenu.addItem(item(t("Settings…", "Настройки…"), #selector(menuSettings), ","))
        appMenu.addItem(item(t("Setup…", "Первое знакомство…"), #selector(menuSetup), ""))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: t("Hide Doppiko", "Скрыть Doppiko"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(item(t("Quit Doppiko", "Завершить Doppiko"), #selector(menuQuit), "q"))
        let fileItem = NSMenuItem(); mainMenu.addItem(fileItem)
        let file = NSMenu(title: t("File", "Файл")); fileItem.submenu = file
        file.addItem(item(t("New chat", "Новый разговор"), #selector(menuNew), "n"))
        file.addItem(item(t("Minimize window", "Свернуть окно"), #selector(menuMinimize), "w"))
        let editItem = NSMenuItem(); mainMenu.addItem(editItem)
        let edit = NSMenu(title: t("Edit", "Правка")); editItem.submenu = edit
        edit.addItem(withTitle: t("Undo", "Отменить"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: t("Cut", "Вырезать"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: t("Copy", "Копировать"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: t("Paste", "Вставить"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: t("Select all", "Выбрать всё"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windowItem = NSMenuItem(); mainMenu.addItem(windowItem)
        let window = NSMenu(title: t("Window", "Окно")); windowItem.submenu = window
        window.addItem(item(t("Minimize", "Свернуть"), #selector(menuMinimize), "m"))
        NSApp.windowsMenu = window
        NSApp.mainMenu = mainMenu
    }

    private func capture(_ window: NSWindow, name: String, to directory: URL) throws {
        guard let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.fileWriteUnknown) }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: directory.appendingPathComponent(name + ".png"))
    }

    private func takeSnapshots(to directory: URL) async {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try writeAIPointerPreview(to: directory.appendingPathComponent("00-pointers.png"))
            // This diagnostic model has persistence disabled. Page captures
            // must remain independent of the real user's first-run status.
            model.showingOnboarding = false
            model.reducedMotion = true
            model.soundEnabled = false
            model.isKeyConfigured = KeychainStore.containsKey()
            model.connectionStatus = model.isKeyConfigured ? model.ui("Connected", "Подключено") : model.ui("Add your OpenAI key", "Добавьте ключ OpenAI")
            model.refreshPermissions()
            guard mainWindow.contentView?.acceptsFirstMouse(for: nil) == true,
                  companionHost.acceptsFirstMouse(for: nil) else { throw snapshotFailure("A hosting surface rejected the first mouse") }
            guard CompanionInteractionPolicy.allowsInteraction(visibility: 0.3, requiresReadableConsent: false),
                  !CompanionInteractionPolicy.allowsInteraction(visibility: 0.3, requiresReadableConsent: true),
                  CompanionInteractionPolicy.allowsInteraction(visibility: 1, requiresReadableConsent: true) else {
                throw snapshotFailure("Consent became interactive before its description was readable")
            }
            mainWindow.setContentSize(NSSize(width: 860, height: 640))
            for (page, name) in [(AppPage.home, "01-home"), (.settings, "02-settings"), (.history, "03-history"), (.addons, "15-addons")] {
                model.page = page
                try await Task.sleep(for: .milliseconds(400))
                try capture(mainWindow, name: name, to: directory)
            }
            showConversation()
            try await Task.sleep(for: .milliseconds(350))
            try capture(conversationPanel, name: "04-chat", to: directory)
            model.apiCooldownUntil = Date().addingTimeInterval(180)
            try await Task.sleep(for: .milliseconds(250))
            try capture(conversationPanel, name: "05-chat-cooldown", to: directory)
            model.page = .home
            try await Task.sleep(for: .milliseconds(250))
            try capture(mainWindow, name: "06-home-cooldown", to: directory)
            model.apiCooldownUntil = nil
            hideConversation()
            try await Task.sleep(for: .milliseconds(180))
            try capture(conversationPanel, name: "07-top-handle", to: directory)
            // Exercise the actual hover reveal, without moving the hardware
            // pointer, recording audio, or sending a model request.
            guard let screen = companionScreen else { throw snapshotFailure("No companion display") }
            let exactTop = CGPoint(x: screen.frame.midX, y: screen.frame.maxY)
            guard companionContainsPointer(exactTop, expanded: false) else {
                throw snapshotFailure("The physical top edge did not activate the handle")
            }
            conversationPanel.resignKey()
            companionHovered = true
            companionHoverChanged(true)
            try await Task.sleep(for: .milliseconds(280))
            guard model.isConversationVisible, !conversationPanel.isKeyWindow else { throw snapshotFailure("Hover reveal changed keyboard focus") }
            try capture(conversationPanel, name: "08-hover-expanded", to: directory)
            let hoverLeaveStarted = CACurrentMediaTime()
            companionHovered = false
            companionHoverChanged(false)
            try await Task.sleep(for: .milliseconds(30))
            guard !model.isConversationVisible else { throw snapshotFailure("Pointer leave did not begin collapse immediately") }
            let hoverLeaveResponse = CACurrentMediaTime() - hoverLeaveStarted
            try await Task.sleep(for: .milliseconds(650))
            guard !model.isConversationVisible else { throw snapshotFailure("Hover leave did not collapse") }
            try capture(conversationPanel, name: "09-hover-collapsed", to: directory)
            let collapsed = conversationPanel.frame
            prepareWindowsForScreenCapture()
            prepareWindowsForScreenCapture()
            guard !conversationPanel.isVisible else { throw snapshotFailure("Capture did not hide the companion") }
            finishWindowsAfterScreenCapture(restore: true)
            guard !conversationPanel.isVisible else { throw snapshotFailure("Nested capture restored the companion early") }
            finishWindowsAfterScreenCapture(restore: true)
            guard conversationPanel.isVisible, conversationPanel.frame == collapsed,
                  !model.isConversationVisible else { throw snapshotFailure("Nested capture lost collapsed geometry") }
            showConversation()
            prepareWindowsForScreenCapture()
            model.isConversationVisible = false
            finishWindowsAfterScreenCapture(restore: true)
            guard conversationPanel.isVisible, !model.isConversationVisible,
                  conversationPanel.frame == companionFrame(expanded: false), companionMotion.sample.reveal == 0 else {
                throw snapshotFailure("Capture restore resurrected a popup after its visibility intent changed")
            }
            model.reducedMotion = false
            hideConversation()
            try await Task.sleep(for: .milliseconds(60))
            showConversation()
            try await waitForSnapshotReveal(atLeast: 1)
            guard conversationPanel.isVisible, model.isConversationVisible, conversationPanel.alphaValue > 0.99,
                  abs(conversationPanel.frame.width - companionFrame(expanded: true).width) < 1,
                  abs(conversationPanel.frame.maxY - companionFrame(expanded: true).maxY) < 1 else {
                throw snapshotFailure("Rapid reopening lost visibility or its top anchor")
            }
            try capture(conversationPanel, name: "10-chat-reopened", to: directory)
            hideConversation()
            try await Task.sleep(for: .milliseconds(350))
            let revealFramesBefore = companionTransitionFrameCount
            let revealMotionExpected = !model.reducedMotion
            companionHovered = true
            companionHoverChanged(true)
            try await waitForSnapshotReveal(atLeast: 0.23)
            let earlyProgress = companionMotion.sample.reveal
            try capture(conversationPanel, name: "12-reveal-early", to: directory)
            try await waitForSnapshotReveal(atLeast: 0.60)
            let middleProgress = companionMotion.sample.reveal
            try capture(conversationPanel, name: "13-reveal-middle", to: directory)
            try await waitForSnapshotReveal(atLeast: 1)
            let finalProgress = companionMotion.sample.reveal
            try capture(conversationPanel, name: "14-reveal-open", to: directory)
            let revealFrameCount = companionTransitionFrameCount - revealFramesBefore
            let earlyAlphaBounds = try snapshotAlphaBounds(name: "12-reveal-early", in: directory)
            let middleAlphaBounds = try snapshotAlphaBounds(name: "13-reveal-middle", in: directory)
            guard let earlyAlphaBounds, let middleAlphaBounds else {
                throw snapshotFailure("A liquid reveal stage was entirely transparent")
            }
            if revealMotionExpected {
                guard earlyProgress < middleProgress, middleProgress < finalProgress, revealFrameCount >= 5 else {
                    throw snapshotFailure("The native liquid reveal did not produce distinct animated stages")
                }
                guard earlyAlphaBounds.minY > 0, middleAlphaBounds.minY > 0 else {
                    throw snapshotFailure("The liquid cap was cropped by the live window bounds")
                }
            }
            model.reducedMotion = true

            // A keyboard reveal outside the pointer stays usable. Once the
            // pointer has entered, leaving collapses even a key, busy panel
            // containing a draft; neither content nor work is discarded.
            hideConversation()
            companionHovered = false
            showConversation()
            companionHasEnteredSinceReveal = false
            scheduleCompanionCollapse()
            try await Task.sleep(for: .milliseconds(520))
            guard model.isConversationVisible else { throw snapshotFailure("Keyboard reveal collapsed before the first pointer entry") }
            let originalDraft = model.draft
            let retainedDraft = "Keep this draft while the task runs."
            model.draft = retainedDraft
            model.setSnapshotState(.thinking)
            companionHovered = true
            companionHoverChanged(true)
            companionHovered = false
            companionHoverChanged(false)
            try await Task.sleep(for: .milliseconds(540))
            guard !model.isConversationVisible, model.draft == retainedDraft, model.mode == .thinking else {
                throw snapshotFailure("Busy hover collapse lost the draft or the active task")
            }
            let logicalCollapsed = companionFrame(expanded: false)
            let oldExpanded = companionFrame(expanded: true)
            let oldOnlyPoint = CGPoint(x: oldExpanded.minX + 12, y: oldExpanded.minY + 12)
            guard !CompanionGeometry.containsInclusive(oldOnlyPoint, in: logicalCollapsed),
                  !companionContainsPointer(oldOnlyPoint, expanded: false) else {
                throw snapshotFailure("The old expanded rectangle can reopen a collapsing panel")
            }
            model.draft = originalDraft

            // Leaving collapses the UI while recording and pending consent
            // remain untouched. Synthetic states never open an audio device.
            showConversation()
            companionHasEnteredSinceReveal = true
            companionHovered = false
            model.pendingApproval = "Native UI diagnostic consent"
            scheduleCompanionCollapse()
            try await Task.sleep(for: .milliseconds(30))
            guard !model.isConversationVisible, model.pendingApproval == "Native UI diagnostic consent" else {
                throw snapshotFailure("Collapsing lost or approved pending consent")
            }
            model.pendingApproval = nil
            showConversation()
            companionHasEnteredSinceReveal = true
            companionHovered = false
            snapshotPressedMouseButtons = 1
            model.setSnapshotState(.listening, microphoneReady: true)
            guard model.isConversationVisible, !canCollapseCompanion() else {
                throw snapshotFailure("An active fixture drag did not retain its expanded recording UI")
            }
            snapshotPressedMouseButtons = 0
            guard canCollapseCompanion() else {
                let markedText = (conversationPanel.firstResponder as? NSTextView)?.hasMarkedText() ?? false
                throw snapshotFailure("Released recording UI cannot collapse: visible=\(model.isConversationVisible), hovered=\(companionHovered), entered=\(companionHasEnteredSinceReveal), captureDepth=\(screenCaptureDepth), suppressed=\(visualResultKeepsWindowsHidden), setup=\(model.showingOnboarding), dismissing=\(companionDismissalInProgress), markedText=\(markedText)")
            }
            scheduleCompanionCollapse()
            guard !model.isConversationVisible else {
                throw snapshotFailure("Eligible recording UI did not collapse synchronously")
            }
            try await Task.sleep(for: .milliseconds(30))
            guard !model.isConversationVisible, model.mode == .listening, model.microphoneReady else {
                throw snapshotFailure("Collapsing interrupted recording state: visible=\(model.isConversationVisible), mode=\(model.mode.rawValue), ready=\(model.microphoneReady), fixtureButtons=\(snapshotPressedMouseButtons)")
            }
            companionHovered = true
            companionHoverChanged(true)
            try await Task.sleep(for: .milliseconds(180))
            guard model.isConversationVisible, model.mode == .listening else {
                throw snapshotFailure("A listening capsule could not reopen for manual Send")
            }
            hideConversation()
            for (mode, name) in [(CompanionMode.thinking, "16-thinking"), (.working, "17-working"),
                                 (.speaking, "18-speaking"), (.listening, "19-microphone-preparing")] {
                model.setSnapshotState(mode)
                try await Task.sleep(for: .milliseconds(180))
                try capture(conversationPanel, name: name, to: directory)
            }
            model.setSnapshotState(.idle)

            // Pixel capture hides the capsule only for the capture lease.
            // Background work restores its compact status, never the popup.
            guard let reentryScreen = companionScreen else { throw snapshotFailure("No re-entry display") }
            let reentryTop = CGPoint(x: reentryScreen.frame.midX, y: reentryScreen.frame.maxY)
            let reentryOutside = CGPoint(x: reentryTop.x, y: reentryTop.y - 100)
            model.setSnapshotState(.thinking)
            prepareWindowsForScreenCapture()
            guard !conversationPanel.isVisible else { throw snapshotFailure("Actual capture did not hide the capsule") }
            finishWindowsAfterScreenCapture(restore: false)
            guard conversationPanel.isVisible, !mainWindow.isVisible, !model.isConversationVisible,
                  !companionTargetExpanded, conversationPanel.frame == companionFrame(expanded: false) else {
                throw snapshotFailure("Background capture did not restore only the compact capsule")
            }
            for mode in [CompanionMode.working, .listening, .thinking] {
                model.setSnapshotState(mode, microphoneReady: mode == .listening)
                guard conversationPanel.isVisible, !model.isConversationVisible, !companionTargetExpanded,
                      companionMotion.sample.activity == 1 else {
                    throw snapshotFailure("A background processing status update hid or expanded the capsule")
                }
            }
            try await Task.sleep(for: .milliseconds(60))
            try capture(conversationPanel, name: "29-background-capsule", to: directory)
            guard try snapshotAlphaBounds(name: "29-background-capsule", in: directory) != nil else {
                throw snapshotFailure("The restored background capsule had no visible pixels")
            }
            // A parked pointer still cannot expand the compact status until
            // it deliberately leaves and re-enters the activation band.
            hiddenHoverReentry.reset(); lastHiddenHoverPoint = nil
            suppressHiddenCompanionHover(at: reentryTop)
            _ = processHiddenCompanionHover(at: reentryTop)
            guard !model.isConversationVisible, conversationPanel.isVisible else {
                throw snapshotFailure("A pointer held at the top reopened a captured background task")
            }
            _ = processHiddenCompanionHover(at: reentryOutside)
            guard !model.isConversationVisible else { throw snapshotFailure("Leaving the hidden activation band revealed UI") }
            _ = processHiddenCompanionHover(at: reentryTop)
            guard model.isConversationVisible, conversationPanel.isVisible, !conversationPanel.isKeyWindow,
                  model.mode == .thinking, !visualResultKeepsWindowsHidden else {
                throw snapshotFailure("Deliberate top re-entry could not inspect the still-running task")
            }
            hideConversation()
            model.setSnapshotState(.idle)

            model.setSnapshotStreamingReply("I can compare both places you indicated. The first is near the waterfront; the second is farther inland.")
            model.setSnapshotState(.thinking)
            showConversation()
            try await Task.sleep(for: .milliseconds(250))
            guard !model.streamingReply.isEmpty else { throw snapshotFailure("Synthetic streaming preview was not available") }
            try capture(conversationPanel, name: "26-streaming", to: directory)
            model.setSnapshotStreamingReply("")
            model.setSnapshotState(.idle)
            model.draft = "Compare the two places I pointed at."
            try await Task.sleep(for: .milliseconds(180))
            guard model.canSend else { throw snapshotFailure("A composed message did not enable Send") }
            try capture(conversationPanel, name: "27-visible-send", to: directory)
            model.draft = ""
            model.setSnapshotCitationReply()
            try await Task.sleep(for: .milliseconds(180))
            guard model.messages.last?.citations.isEmpty == false else { throw snapshotFailure("Synthetic cited answer was not available") }
            try capture(conversationPanel, name: "28-cited-answer", to: directory)
            hideConversation()

            try await takeTranscriptSnapshots(to: directory)
            let setupCount = try await takeOnboardingSnapshots(to: directory)
            let checks: [String: Any] = ["passed": true, "singleCompanionWindow": true,
                "physicalTopEdgeActivates": true, "oldExpandedBoundsDoNotReactivate": true,
                "hoverExpanded": true, "hoverDidNotBecomeKey": true, "hoverCollapsed": true,
                "hoverLeaveResponseSeconds": hoverLeaveResponse, "staleCapturePopupNotRestored": true,
                "streamingPreviewRendered": true, "enabledSendRendered": true, "citedAnswerRendered": true,
                "keyboardRevealWaitsForFirstEntry": true, "keyBusyDraftCollapsed": true,
                "draftRetained": true, "busyStateRetained": true,
                "pendingConsentRetainedWhenCollapsed": true, "recordingStateRetainedWhenCollapsed": true,
                "listeningCapsuleReopens": true,
                "snapshotPhysicalInputIsolated": true, "activeDragBlocksCollapse": true,
                "firstMouseAccepted": true,
                "consentReadabilityGuard": true,
                "restoredChatOpensAtLatest": true, "reopenedChatOpensAtLatest": true,
                "equalCountSessionOpensAtLatest": true, "streamingPreservesHistoryReading": true,
                "hiddenTopRequiresExitAndReentry": true, "hiddenTopReentryPreservesWork": true,
                "backgroundCapsuleRestoredAfterCapture": true, "backgroundCapsuleStatusUpdates": true,
                "collapsedRestoredAfterNestedCapture": true, "rapidReopen": true,
                "liquidRevealProgress": [earlyProgress, middleProgress, finalProgress],
                "liquidRevealFrameCount": revealFrameCount,
                "liquidEarlyAlphaBounds": [earlyAlphaBounds.minX, earlyAlphaBounds.minY, earlyAlphaBounds.width, earlyAlphaBounds.height],
                "liquidMiddleAlphaBounds": [middleAlphaBounds.minX, middleAlphaBounds.minY, middleAlphaBounds.width, middleAlphaBounds.height],
                "liquidRevealMotionEnabled": revealMotionExpected,
                "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
                "onboardingStepsRendered": setupCount, "onboardingCallbacksInvoked": 0,
                "topAnchor": conversationPanel.frame.maxY, "screenTop": companionScreen?.frame.maxY ?? 0,
                "hardwareMouseEvents": false, "apiUsed": false]
            try JSONSerialization.data(withJSONObject: checks, options: [.prettyPrinted, .sortedKeys])
                .write(to: directory.appendingPathComponent("companion-checks.json"))
            try "Native UI snapshots only. No recording, API calls, screen reading or computer actions were triggered.\n".write(to: directory.appendingPathComponent("render-result.txt"), atomically: true, encoding: .utf8)
            print("DOPPIKO_SNAPSHOTS_OK \(directory.path)")
            NSApp.terminate(nil)
        } catch {
            fputs("DOPPIKO_SNAPSHOT_ERROR \(error)\n", stderr)
            NSApp.terminate(nil)
        }
    }

    private func snapshotFailure(_ description: String) -> NSError {
        NSError(domain: "Doppiko.NativeSnapshot", code: 1,
                userInfo: [NSLocalizedDescriptionKey: description])
    }

    private func transcriptProbe(in root: NSView?) -> TranscriptScrollInteractionView? {
        guard let root else { return nil }
        if let probe = root as? TranscriptScrollInteractionView, probe.isAttachedToViewport,
           let scroll = probe.enclosingScrollView, !scroll.isHiddenOrHasHiddenAncestor {
            let session = TranscriptSessionIdentity(conversationID: model.currentConversationID,
                firstUserMessageID: model.messages.first(where: { $0.role == .user })?.id)
            if probe.scrollState?.session == session { return probe }
        }
        for child in root.subviews {
            if let probe = transcriptProbe(in: child) { return probe }
        }
        return nil
    }

    private func resumeTranscriptFollowing(in window: NSWindow?, source: String) {
        guard let root = window?.contentView else { return }
        var seen = Set<ObjectIdentifier>()
        func visit(_ view: NSView) {
            if let probe = view as? TranscriptScrollInteractionView, probe.isAttachedToViewport,
               let state = probe.scrollState, seen.insert(ObjectIdentifier(state)).inserted {
                state.resumeFollowing(source: source)
            }
            for child in view.subviews { visit(child) }
        }
        visit(root)
    }

    private func waitForTranscriptBottom(in window: NSWindow) async throws -> TranscriptScrollInteractionView {
        let deadline = CACurrentMediaTime() + 1.5
        var lastDistance: CGFloat = -1
        while CACurrentMediaTime() < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if let probe = transcriptProbe(in: window.contentView), let scroll = probe.enclosingScrollView,
               let document = scroll.documentView,
               document.bounds.height > scroll.documentVisibleRect.height * 2,
               let distance = TranscriptScrollPolicy.remainingDistance(documentBounds: document.bounds,
                   visibleRect: scroll.documentVisibleRect, isFlipped: document.isFlipped) {
                lastDistance = distance
                if distance <= 3 { return probe }
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw snapshotFailure("A long transcript did not open at its latest message: distance=\(lastDistance)")
    }

    private func takeTranscriptSnapshots(to directory: URL) async throws {
        let messages = (0..<24).map { index in
            ChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Message \(index + 1). " + String(repeating: "This disposable conversation checks that previous work stays readable while new responses arrive. ", count: 4))
        }
        model.setSnapshotConversation(messages: messages, id: UUID())
        model.page = .home
        showMain()
        _ = try await waitForTranscriptBottom(in: mainWindow)
        try capture(mainWindow, name: "30-chat-history-latest", to: directory)
        showConversation()
        _ = try await waitForTranscriptBottom(in: conversationPanel)
        hideConversation()
        showConversation()
        let probe = try await waitForTranscriptBottom(in: conversationPanel)
        try capture(conversationPanel, name: "31-chat-reopened-latest", to: directory)

        guard let scroll = probe.enclosingScrollView, let document = scroll.documentView else {
            throw snapshotFailure("The transcript did not expose its own native viewport")
        }
        let visibleHeight = scroll.documentVisibleRect.height
        let historyY = document.isFlipped ? document.bounds.minY + 320
            : document.bounds.maxY - visibleHeight - 320
        scroll.contentView.scroll(to: CGPoint(x: scroll.contentView.bounds.minX, y: historyY))
        scroll.reflectScrolledClipView(scroll.contentView)
        // Inject only the intent callback used after native wheel/scroller
        // input. No event is posted and no physical cursor or other app moves.
        probe.reportUserScrollPosition()
        try await Task.sleep(for: .milliseconds(80))
        let before = scroll.documentVisibleRect.minY
        let documentHeightBefore = document.bounds.height
        let documentOriginBefore = document.bounds.minY
        guard probe.lastReportedFollowsLatest == false, probe.scrollState?.followsLatest == false else {
            throw snapshotFailure("History reading did not disable following: reported=\(String(describing: probe.lastReportedFollowsLatest)), actual=\(String(describing: probe.scrollState?.followsLatest))")
        }
        guard abs(before - historyY) <= 3 else {
            throw snapshotFailure("Opting out of following moved the reader: requested=\(historyY), actual=\(before), documentHeight=\(documentHeightBefore), documentOrigin=\(documentOriginBefore), \(transcriptScrollDiagnostic(probe))")
        }
        model.setSnapshotStreamingReply(String(repeating: "A new response arrives while the earlier conversation is being read. ", count: 15))
        try await Task.sleep(for: .milliseconds(180))
        guard abs(scroll.documentVisibleRect.minY - before) <= 3 else {
            throw snapshotFailure("Streaming pulled a reader away from the earlier conversation: before=\(before), after=\(scroll.documentVisibleRect.minY), documentBefore=\(documentHeightBefore), documentAfter=\(document.bounds.height), originBefore=\(documentOriginBefore), originAfter=\(document.bounds.minY), \(transcriptScrollDiagnostic(probe))")
        }
        try capture(conversationPanel, name: "32-chat-reading-history", to: directory)
        model.setSnapshotStreamingReply("")
        model.setSnapshotConversation(messages: messages.map { ChatMessage(role: $0.role, text: "Second chat. " + $0.text) }, id: UUID())
        _ = try await waitForTranscriptBottom(in: conversationPanel)
        try capture(conversationPanel, name: "33-chat-session-latest", to: directory)
        hideConversation()
        model.newConversation()
        hideConversation()
    }

    private func transcriptScrollDiagnostic(_ probe: TranscriptScrollInteractionView) -> String {
        guard let state = probe.scrollState else { return "scrollState=missing" }
        return "following=\(state.followsLatest), intentRevision=\(state.intentRevision), requestSource=\(state.lastRequestSource), appliedSource=\(state.lastAppliedSource), appliedRevision=\(String(describing: state.lastAppliedRevision))"
    }

    private func waitForSnapshotReveal(atLeast progress: CGFloat) async throws {
        let deadline = CACurrentMediaTime() + 1.5
        while companionMotion.sample.reveal < progress {
            guard CACurrentMediaTime() < deadline else { throw snapshotFailure("Timed out waiting for liquid reveal") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func snapshotAlphaBounds(name: String, in directory: URL) throws -> CGRect? {
        let data = try Data(contentsOf: directory.appendingPathComponent(name + ".png"))
        guard let rep = NSBitmapImageRep(data: data), rep.hasAlpha, rep.bitsPerSample == 8,
              let bytes = rep.bitmapData else { throw snapshotFailure("Could not inspect reveal alpha") }
        let pixelStride = rep.bitsPerPixel / 8
        guard pixelStride >= rep.samplesPerPixel else { throw snapshotFailure("Unexpected reveal pixel layout") }
        var alpha = rep.bitmapFormat.contains(.alphaFirst) ? 0 : rep.samplesPerPixel - 1
        if rep.bitmapFormat.contains(.thirtyTwoBitLittleEndian), pixelStride == 4 { alpha = 3 - alpha }
        var minX = rep.pixelsWide, minY = rep.pixelsHigh, maxX = -1, maxY = -1
        for y in 0..<rep.pixelsHigh {
            let row = bytes.advanced(by: y * rep.bytesPerRow)
            for x in 0..<rep.pixelsWide where row[x * pixelStride + alpha] > 0 {
                minX = min(minX, x); minY = min(minY, y)
                maxX = max(maxX, x); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(x: CGFloat(minX), y: CGFloat(minY), width: CGFloat(maxX - minX + 1), height: CGFloat(maxY - minY + 1))
    }

    private func takeOnboardingSnapshots(to directory: URL) async throws -> Int {
        // Every callback is inert and counted: even an accidental onAppear
        // invocation fails this diagnostic instead of requesting access.
        var callbackCount = 0
        let demoProfile = DoppikoUserProfile(language: .english, displayName: "Alex",
                                             motion: .balanced, voice: "marin")
        let readyPermissions = SetupPermissions(microphone: true, screen: true, accessibility: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 660),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.backgroundColor = NSColor(white: 10.0 / 255, alpha: 1)
        window.appearance = NSAppearance(named: .aqua)
        window.center()
        defer { window.orderOut(nil) }
        for step in OnboardingStep.allCases {
            let view = OnboardingView(profile: .constant(demoProfile), apiKey: .constant(""),
                                      isKeyConfigured: true, permissions: readyPermissions, initialStep: step,
                                      onSaveKey: { callbackCount += 1 },
                                      onPermission: { _ in callbackCount += 1 },
                                      onPreviewVoice: { callbackCount += 1 },
                                      onRestart: { callbackCount += 1 },
                                      onComplete: { callbackCount += 1 })
            window.contentView = FirstMouseHostingView(rootView: view)
            window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(540))
            try capture(window, name: String(format: "%02d-setup-%@", 20 + step.rawValue, String(describing: step)), to: directory)
        }
        guard callbackCount == 0 else { throw snapshotFailure("Rendering setup invoked a side-effect callback") }
        return OnboardingStep.allCases.count
    }

}

@MainActor
final class HotKeyController {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void
    private var enabled = false
    init(action: @escaping () -> Void) {
        self.action = action
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated { Unmanaged<HotKeyController>.fromOpaque(userData).takeUnretainedValue().action() }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
    }
    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef); self.hotKeyRef = nil }
        enabled = value
        if value {
            let identifier = EventHotKeyID(signature: 0x4450504B, id: 1)
            let result = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), identifier, GetApplicationEventTarget(), 0, &hotKeyRef)
            if result != noErr { NSLog("Doppiko: Option+Space registration failed (%d)", result) }
        }
    }
    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
