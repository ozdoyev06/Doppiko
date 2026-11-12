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
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model: AppModel
    private var mainWindow: NSWindow!
    private var conversationPanel: CompanionPanel!
    private var statusPanel: CompanionPanel!
    private var controlsPopover: NSPopover!
    private var statusItem: NSStatusItem!
    private var hotkey: HotKeyController?
    private var keyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var escapeHeld = false
    private var modifierTimer: Timer?
    private var pushToTalkHeld = false
    private var pushToTalkSuppressed = false
    private var subscriptions = Set<AnyCancellable>()
    private var hideGeneration = 0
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
        makeStatusPanel()
        makeStatusItem()
        if !isSnapshot {
            DistributedNotificationCenter.default().addObserver(self,
                selector: #selector(showExistingMainWindow(_:)),
                name: GUIInstanceGuard.showMainNotification, object: nil)
        }
        model.prepareForDesktopAction = { [weak self] in
            self?.mainWindow.orderOut(nil)
            self?.conversationPanel.orderOut(nil)
            self?.model.isConversationVisible = false
            self?.controlsPopover.performClose(nil)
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
        } else {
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
        mainWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 560), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        mainWindow.title = "Doppiko"
        mainWindow.titlebarAppearsTransparent = true
        mainWindow.titleVisibility = .hidden
        mainWindow.isReleasedWhenClosed = false
        mainWindow.minSize = NSSize(width: 640, height: 460)
        mainWindow.backgroundColor = NSColor(white: 10.0 / 255, alpha: 1)
        mainWindow.appearance = NSAppearance(named: .darkAqua)
        mainWindow.delegate = self
        mainWindow.center()
        if !isSnapshot { mainWindow.setFrameAutosaveName("DoppikoMainWindowMinimal") }
        mainWindow.contentView = NSHostingView(rootView: MainView(model: model, openConversation: { [weak self] in self?.showConversation() }, showGuide: { [weak self] in self?.showGuide() }, previewVoice: { [weak self] in self?.previewVoice() }))
    }

    private func makeConversationPanel() {
        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let height = min(500, frame.height - 60)
        conversationPanel = CompanionPanel(contentRect: NSRect(x: frame.maxX - 424, y: frame.minY + 50, width: 400, height: height), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        configureFloating(conversationPanel)
        conversationPanel.contentView = NSHostingView(rootView: ConversationView(model: model, close: { [weak self] in self?.hideConversation() }, showMain: { [weak self] in self?.showMain() }))
        conversationPanel.identifier = NSUserInterfaceItemIdentifier("DoppikoConversation")
    }

    private func makeStatusPanel() {
        statusPanel = CompanionPanel(contentRect: NSRect(x: 0, y: 0, width: 204, height: 44), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        statusPanel.acceptsKeyboard = false
        configureFloating(statusPanel)
        statusPanel.contentView = NSHostingView(rootView:
            StatusPillView(model: model, stop: { [weak self] in self?.model.stop() }, openConversation: { [weak self] in self?.showConversation() })
                .padding(4))
    }

    private func updateStatusPanel(_ mode: CompanionMode) {
        guard !isSnapshot else { return }
        if mode == .idle {
            visualResultKeepsWindowsHidden = false
            statusPanel.orderOut(nil)
            return
        }
        guard screenCaptureDepth == 0, !visualResultKeepsWindowsHidden else {
            statusPanel.orderOut(nil)
            return
        }
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            statusPanel.setFrameOrigin(NSPoint(x: frame.midX - 102, y: frame.minY + 16))
        }
        statusPanel.orderFrontRegardless()
    }

    /// Remove only Doppiko's interactive UI and HUD. Cursor, live gesture and
    /// drawing feedback have their own capture lifecycle in DesktopController.
    private func prepareWindowsForScreenCapture() {
        screenCaptureDepth += 1
        guard screenCaptureDepth == 1 else { return }
        screenCaptureRestoreAllowed = true
        screenCaptureWasActive = NSApp.isActive
        hideGeneration += 1 // Invalidate an older compact-window fade-out.
        let windows: [NSWindow?] = [mainWindow, conversationPanel, statusPanel]
        screenCaptureHiddenWindows = windows.compactMap { $0 }.filter { $0.isVisible && !$0.isMiniaturized }
        if let controlsPopover {
            let animated = controlsPopover.animates
            controlsPopover.animates = false
            controlsPopover.close()
            controlsPopover.animates = animated
        }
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
            statusPanel.orderOut(nil)
            return
        }
        visualResultKeepsWindowsHidden = false
        for window in windows where !window.isMiniaturized {
            if window === conversationPanel && !model.isConversationVisible { continue }
            if window === statusPanel && (isSnapshot || !model.isBusy) { continue }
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
        model.$alwaysOnTop.removeDuplicates().sink { [weak self] onTop in
            self?.conversationPanel.level = onTop ? .floating : .normal
            self?.statusPanel.level = onTop ? .floating : .normal
        }.store(in: &subscriptions)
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
            else if !visible && self.conversationPanel.isVisible { self.dismissConversation() }
        }.store(in: &subscriptions)
        model.$mode.removeDuplicates().sink { [weak self] mode in
            self?.updateStatusPanel(mode)
        }.store(in: &subscriptions)
    }

    func showMain() {
        guard screenCaptureDepth == 0 else { return }
        visualResultKeepsWindowsHidden = false
        controlsPopover?.performClose(nil)
        constrain(mainWindow)
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showConversation() {
        controlsPopover?.performClose(nil)
        if model.isConversationVisible { presentConversation() }
        else { model.isConversationVisible = true }
    }

    private func presentConversation() {
        guard screenCaptureDepth == 0 else { return }
        visualResultKeepsWindowsHidden = false
        hideGeneration += 1
        constrain(conversationPanel)
        conversationPanel.alphaValue = model.reducedMotion ? 1 : 0
        conversationPanel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = model.reducedMotion ? 0 : 0.22
            conversationPanel.animator().alphaValue = 1
        }
    }

    func hideConversation() {
        if model.isConversationVisible { model.isConversationVisible = false }
        else if conversationPanel.isVisible { dismissConversation() }
    }

    private func dismissConversation() {
        hideGeneration += 1
        let generation = hideGeneration
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = model.reducedMotion ? 0 : 0.16
            conversationPanel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.hideGeneration == generation, !self.model.isConversationVisible else { return }
                self.conversationPanel.orderOut(nil)
            }
        })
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
        controlsPopover?.performClose(nil)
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
        constrain(mainWindow); constrain(conversationPanel)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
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
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    private func makeStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let image = NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: "Doppiko") {
            image.isTemplate = true; statusItem.button?.image = image
        }
        statusItem.button?.toolTip = "Doppiko · Option + Space"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(menuQuickControls)
        controlsPopover = NSPopover()
        controlsPopover.behavior = .transient
        controlsPopover.animates = !model.reducedMotion
        controlsPopover.appearance = NSAppearance(named: .darkAqua)
        controlsPopover.contentViewController = NSHostingController(rootView: QuickControlsView(model: model,
            close: { [weak self] in self?.controlsPopover.performClose(nil) },
            openConversation: { [weak self] in self?.showConversation() },
            showSettings: { [weak self] in self?.controlsPopover.performClose(nil); self?.menuSettings() },
            replayOnboarding: { [weak self] in
                self?.controlsPopover.performClose(nil); self?.model.page = .settings; self?.showMain()
            }, quit: { NSApp.terminate(nil) }))
    }

    @objc private func menuQuickControls() {
        guard let button = statusItem.button else { return }
        if controlsPopover.isShown { controlsPopover.performClose(nil) }
        else { controlsPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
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
            mainWindow.setContentSize(NSSize(width: 700, height: 560))
            for (page, name) in [(AppPage.home, "01-home"), (.settings, "02-settings"), (.history, "03-history")] {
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
