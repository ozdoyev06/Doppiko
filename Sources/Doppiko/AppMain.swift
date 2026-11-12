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
        if arguments.contains("--microphone-check") {
            Task { @MainActor in let code = await MicrophoneSmoke.run(); exit(code) }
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
    // These panels have their own safe-area geometry. AppKit's ordinary
    // window constraint would push the top anchor below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model: AppModel
    private var mainWindow: NSWindow!
    private var conversationPanel: CompanionPanel!
    private var companionHost: NSHostingView<TopCompanionView>!
    private var companionScreen: NSScreen?
    private var hoverTimer: Timer?
    private var hoverOpenTask: Task<Void, Never>?
    private var hoverCloseTask: Task<Void, Never>?
    private var companionHovered = false
    private var companionPinned = false
    private var addonAutomationActive = false
    private var hotkey: HotKeyController?
    private var keyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var escapeHeld = false
    private var modifierTimer: Timer?
    private var pushToTalkHeld = false
    private var pushToTalkSuppressed = false
    private var subscriptions = Set<AnyCancellable>()
    private var isSnapshot = false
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
            self?.hoverOpenTask?.cancel(); self?.hoverCloseTask?.cancel()
            self?.mainWindow.orderOut(nil)
            self?.companionPinned = false
            self?.model.isConversationVisible = false
            self?.conversationPanel.orderOut(nil)
        }
        model.prepareForScreenCapture = { [weak self] in
            self?.prepareWindowsForScreenCapture()
        }
        model.finishScreenCapture = { [weak self] restore in
            self?.finishWindowsAfterScreenCapture(restore: restore)
        }
        if !isSnapshot {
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
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, !DesktopInputOrigin.isOwnEvent(event) else { return event }
            self?.handleEscape()
            return nil
        }
        if !isSnapshot {
            globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, !DesktopInputOrigin.isOwnEvent(event) else { return }
                Task { @MainActor in self?.handleEscape() }
            }
        }
        if startedByHotkey {
            // The helper never queues a recording. Only the current physical
            // modifier state may start one after the runtime is ready.
            updatePushToTalk()
        } else if isSnapshot || !model.isKeyConfigured || !model.permissionsReady {
            if !model.isKeyConfigured || !model.permissionsReady { model.page = .settings }
            showMain()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screenConfigurationChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if !isSnapshot {
            Task { @MainActor [weak self] in self?.model.synchronizeHotkeyLauncher() }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > index + 1 {
            Task { await takeSnapshots(to: URL(fileURLWithPath: CommandLine.arguments[index + 1])) }
        }
    }

    private func makeMainWindow() {
        mainWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 600), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        mainWindow.title = "Doppiko"
        mainWindow.titlebarAppearsTransparent = true
        mainWindow.titleVisibility = .hidden
        mainWindow.isReleasedWhenClosed = false
        mainWindow.minSize = NSSize(width: 700, height: 500)
        mainWindow.backgroundColor = NSColor(white: 10.0 / 255, alpha: 1)
        mainWindow.appearance = NSAppearance(named: .darkAqua)
        mainWindow.delegate = self
        mainWindow.center()
        if !isSnapshot { mainWindow.setFrameAutosaveName("DoppikoMainWindowMinimal") }
        mainWindow.contentView = NSHostingView(rootView: MainView(model: model, openConversation: { [weak self] in self?.showConversation() }, showGuide: { [weak self] in self?.showGuide() }, previewVoice: { [weak self] in self?.previewVoice() }))
    }

    private func interactionScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
    }

    private func companionFrame(expanded: Bool, mode: CompanionMode? = nil) -> NSRect {
        let screen = companionScreen ?? interactionScreen()
        let frame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return CompanionGeometry.frame(screenFrame: frame, visibleFrame: screen?.visibleFrame ?? frame,
                                       safeAreaTop: screen?.safeAreaInsets.top ?? 0,
                                       expanded: expanded, busy: (mode ?? model.mode) != .idle)
    }

    private func companionView(expanded: Bool? = nil) -> TopCompanionView {
        TopCompanionView(model: model, expanded: expanded ?? model.isConversationVisible, focusInput: companionPinned,
                         close: { [weak self] in self?.hideConversation() },
                         showMain: { [weak self] in self?.model.page = .settings; self?.showMain() },
                         open: { [weak self] in self?.showConversation() })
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
        conversationPanel.isMovable = false
        conversationPanel.delegate = self
        companionHost = NSHostingView(rootView: companionView())
        companionHost.sizingOptions = []
        conversationPanel.contentView = companionHost
        conversationPanel.identifier = NSUserInterfaceItemIdentifier("DoppikoCompanion")
    }

    private func updateStatusPanel(_ mode: CompanionMode) {
        if mode == .idle { visualResultKeepsWindowsHidden = false }
        guard screenCaptureDepth == 0, !visualResultKeepsWindowsHidden else { return }
        renderCompanion(mode: mode)
        if mode == .idle && !companionHovered { scheduleCompanionCollapse() }
    }

    private func renderCompanion(expanded requested: Bool? = nil, mode: CompanionMode? = nil, animated: Bool = true) {
        guard screenCaptureDepth == 0, !visualResultKeepsWindowsHidden else { return }
        let expanded = requested ?? model.isConversationVisible
        conversationPanel.acceptsKeyboard = expanded
        companionHost.rootView = companionView(expanded: expanded)
        let target = companionFrame(expanded: expanded, mode: mode)
        if !conversationPanel.isVisible {
            conversationPanel.setFrame(target, display: false)
            conversationPanel.alphaValue = 1
            conversationPanel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = !animated || model.reducedMotion ? 0 : (expanded ? 0.38 : 0.3)
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.88, 0.3, 1)
            conversationPanel.animator().setFrame(target, display: true)
            conversationPanel.animator().alphaValue = 1
        }
    }

    private func updateCompanionHover() {
        guard screenCaptureDepth == 0, !visualResultKeepsWindowsHidden,
              conversationPanel.isVisible else {
            companionHovered = false
            hoverOpenTask?.cancel(); hoverCloseTask?.cancel()
            return
        }
        let inside = conversationPanel.frame.contains(NSEvent.mouseLocation)
        guard inside != companionHovered else { return }
        companionHovered = inside
        companionHoverChanged(inside)
    }

    private func companionHoverChanged(_ inside: Bool) {
        hoverOpenTask?.cancel(); hoverCloseTask?.cancel()
        if inside {
            guard !model.isConversationVisible, model.mode != .listening else { return }
            hoverOpenTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self, self.companionHovered,
                      self.screenCaptureDepth == 0, !self.visualResultKeepsWindowsHidden,
                      self.model.mode != .listening else { return }
                // Hover reveals the input without activating the app or
                // becoming key. A click or keyboard shortcut opts into typing.
                self.companionPinned = false
                self.model.isConversationVisible = true
            }
        } else {
            scheduleCompanionCollapse()
        }
    }

    private func scheduleCompanionCollapse() {
        hoverCloseTask?.cancel()
        hoverCloseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled, let self, !self.companionHovered,
                  !self.companionPinned, !self.conversationPanel.isKeyWindow,
                  self.model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !self.model.isBusy, self.model.pendingApproval == nil else { return }
            self.hideConversation()
        }
    }

    /// Remove only Doppiko's interactive UI and HUD. Cursor, live gesture and
    /// drawing feedback have their own capture lifecycle in DesktopController.
    private func prepareWindowsForScreenCapture() {
        screenCaptureDepth += 1
        guard screenCaptureDepth == 1 else { return }
        screenCaptureRestoreAllowed = true
        screenCaptureWasActive = NSApp.isActive
        hoverOpenTask?.cancel(); hoverCloseTask?.cancel()
        let windows: [NSWindow?] = [mainWindow, conversationPanel]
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
        guard screenCaptureRestoreAllowed else {
            visualResultKeepsWindowsHidden = model.isBusy
            // Keep the visibility state aligned with the hidden compact panel,
            // so the next explicit Option-Space reopens it on the first press.
            model.isConversationVisible = false
            mainWindow.orderOut(nil)
            conversationPanel.orderOut(nil)
            return
        }
        visualResultKeepsWindowsHidden = false
        for window in windows where !window.isMiniaturized {
            if window === conversationPanel { window.setFrame(companionFrame(expanded: model.isConversationVisible), display: false) }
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
            if visible { self.presentConversation() }
            else { self.dismissConversation() }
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
        visualResultKeepsWindowsHidden = false
        hideConversation()
        constrain(mainWindow)
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showConversation() {
        guard screenCaptureDepth == 0 else { return }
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
        guard screenCaptureDepth == 0 else { return }
        visualResultKeepsWindowsHidden = false
        renderCompanion(expanded: true)
        if companionPinned {
            conversationPanel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func hideConversation() {
        companionPinned = false
        hoverOpenTask?.cancel(); hoverCloseTask?.cancel()
        if model.isConversationVisible { model.isConversationVisible = false }
        else { dismissConversation() }
    }

    private func dismissConversation() {
        companionPinned = false
        if conversationPanel.isKeyWindow { conversationPanel.resignKey() }
        renderCompanion(expanded: false)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard screenCaptureDepth == 0, notification.object as? NSWindow === conversationPanel else { return }
        companionPinned = false
        scheduleCompanionCollapse()
    }

    func toggleConversation() {
        if model.isConversationVisible { hideConversation() } else { showConversation() }
    }

    func showGuide() {
        model.page = .settings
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

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === conversationPanel { hideConversation(); return false }
        sender.orderOut(nil)
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain(); return true
    }

    @objc private func showExistingMainWindow(_ notification: Notification) {
        showMain()
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.stop()
        hotkey?.setEnabled(false)
        modifierTimer?.invalidate()
        hoverTimer?.invalidate()
        hoverOpenTask?.cancel(); hoverCloseTask?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    private func updatePushToTalk() {
        let escapeDown = DesktopInputOrigin.physicalEscapeDown
        if escapeDown && !escapeHeld { handleEscape() }
        escapeHeld = escapeDown
        // Read the hardware state, excluding keyboard events posted by tools.
        let flags = CGEventSource.flagsState(.hidSystemState)
        let modifiersHeld = flags.contains(.maskControl) && flags.contains(.maskAlternate)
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
    @objc private func menuQuit() { NSApp.terminate(nil) }
    @objc private func menuNew() { model.newConversation(); showConversation() }

    private func setupApplicationMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem(); mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "Doppiko"); appItem.submenu = appMenu
        let about = NSMenuItem(title: "О Doppiko", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(about)
        appMenu.addItem(item("Настройки…", #selector(menuSettings), ","))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Скрыть Doppiko", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(item("Завершить Doppiko", #selector(menuQuit), "q"))
        let fileItem = NSMenuItem(); mainMenu.addItem(fileItem)
        let file = NSMenu(title: "Файл"); fileItem.submenu = file
        file.addItem(item("Новый разговор", #selector(menuNew), "n"))
        file.addItem(withTitle: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let editItem = NSMenuItem(); mainMenu.addItem(editItem)
        let edit = NSMenu(title: "Правка"); editItem.submenu = edit
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windowItem = NSMenuItem(); mainMenu.addItem(windowItem)
        let window = NSMenu(title: "Окно"); windowItem.submenu = window
        window.addItem(withTitle: "Свернуть", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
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
            model.reducedMotion = true
            model.soundEnabled = false
            model.isKeyConfigured = KeychainStore.containsKey()
            model.connectionStatus = model.isKeyConfigured ? "Ключ сохранён" : "Добавьте ключ OpenAI"
            model.refreshPermissions()
            mainWindow.setContentSize(NSSize(width: 820, height: 600))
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
            conversationPanel.resignKey()
            companionHovered = true
            companionHoverChanged(true)
            try await Task.sleep(for: .milliseconds(280))
            guard model.isConversationVisible, !conversationPanel.isKeyWindow else { throw CocoaError(.coderValueNotFound) }
            try capture(conversationPanel, name: "08-hover-expanded", to: directory)
            companionHovered = false
            companionHoverChanged(false)
            try await Task.sleep(for: .milliseconds(650))
            guard !model.isConversationVisible else { throw CocoaError(.coderValueNotFound) }
            try capture(conversationPanel, name: "09-hover-collapsed", to: directory)
            let collapsed = conversationPanel.frame
            prepareWindowsForScreenCapture()
            prepareWindowsForScreenCapture()
            guard !conversationPanel.isVisible else { throw CocoaError(.coderValueNotFound) }
            finishWindowsAfterScreenCapture(restore: true)
            guard !conversationPanel.isVisible else { throw CocoaError(.coderValueNotFound) }
            finishWindowsAfterScreenCapture(restore: true)
            guard conversationPanel.isVisible, conversationPanel.frame == collapsed,
                  !model.isConversationVisible else { throw CocoaError(.coderValueNotFound) }
            model.reducedMotion = false
            hideConversation()
            try await Task.sleep(for: .milliseconds(60))
            showConversation()
            try await Task.sleep(for: .milliseconds(450))
            guard conversationPanel.isVisible, model.isConversationVisible, conversationPanel.alphaValue > 0.99,
                  abs(conversationPanel.frame.width - companionFrame(expanded: true).width) < 1,
                  abs(conversationPanel.frame.maxY - companionFrame(expanded: true).maxY) < 1 else {
                throw CocoaError(.coderValueNotFound)
            }
            try capture(conversationPanel, name: "10-chat-reopened", to: directory)
            hideConversation()
            try await Task.sleep(for: .milliseconds(350))
            companionHovered = true
            companionHoverChanged(true)
            try await Task.sleep(for: .milliseconds(210))
            try capture(conversationPanel, name: "12-reveal-early", to: directory)
            try await Task.sleep(for: .milliseconds(100))
            try capture(conversationPanel, name: "13-reveal-middle", to: directory)
            try await Task.sleep(for: .milliseconds(240))
            try capture(conversationPanel, name: "14-reveal-open", to: directory)
            model.reducedMotion = true
            let checks: [String: Any] = ["passed": true, "singleCompanionWindow": true,
                "hoverExpanded": true, "hoverDidNotBecomeKey": true, "hoverCollapsed": true,
                "collapsedRestoredAfterNestedCapture": true, "rapidReopen": true,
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
