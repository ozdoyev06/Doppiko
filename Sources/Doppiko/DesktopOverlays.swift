import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

/// Feedback windows never activate or intercept the user's mouse/keyboard.
@MainActor
private class DesktopFeedbackPanel: NSPanel {
    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        identifier = .init("DoppikoFeedback")
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        isReleasedWhenClosed = false
        animationBehavior = .none
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A presentation-only pointer. The input controller drives this window at
/// the same coordinates as real events; it never dispatches or consumes input.
@MainActor
final class DesktopAIPointer {
    private var panel: DesktopFeedbackPanel?
    private var departingPanel: DesktopFeedbackPanel?
    private var pointerView: AIPointerView?
    private var animationTimer: Timer?
    private var captionTimer: Timer?
    private var captionGeneration = UUID()
    private var active = false
    private var ownership = AICursorCompanionOwnership()
    private var followTarget: CGPoint?
    var thinking = false { didSet { if thinking != oldValue { startAnimationIfNeeded() } } }
    private var orbitAnchor: (mouse: CGPoint, display: CGRect)?
    private var lastAnimationTime: TimeInterval = 0
    private var mouseMonitors: [Any] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var lockObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var asleep = false
    private var locked = false
    private var reducedMotion = false
    private var phase: DesktopCursorPhase = .idle
    private var preferences = AICursorPreferences()
    private var language: AppLanguage = .english
    private var caption = ""
    private var displayBounds: [CGRect] = []
    private var coversSystemCursor = false
    private var systemCursorHidden = false
    private(set) var position: CGPoint?
    var presentedTip: CGPoint? {
        guard let panel, panel.isVisible, let view = pointerView, view.window === panel else { return nil }
        let screenPoint = panel.convertPoint(toScreen: view.convert(view.tip, to: nil))
        return CGPoint(x: screenPoint.x, y: CGDisplayBounds(CGMainDisplayID()).height - screenPoint.y)
    }
    var isVisible: Bool { active && panel?.isVisible == true }
    var hardwareCursorRestored: Bool { !systemCursorHidden }

    deinit {
        animationTimer?.invalidate(); captionTimer?.invalidate()
        if systemCursorHidden { NSCursor.unhide() }
        panel?.orderOut(nil); departingPanel?.orderOut(nil)
        for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for observer in lockObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    func setCompanionEnabled(_ enabled: Bool, reducedMotion: Bool = false) {
        self.reducedMotion = reducedMotion
        pointerView?.setReducedMotion(reducedMotion)
        ownership.enabled = enabled
        if enabled {
            installLifecycleObservers()
            installMouseMonitors()
            if !ownership.actionOwned { returnToCompanion() }
        } else {
            for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
            mouseMonitors.removeAll()
            followTarget = nil
            if !ownership.actionOwned { hide(immediate: true) }
        }
    }

    func setReducedMotion(_ value: Bool) {
        guard reducedMotion != value else { return }
        reducedMotion = value
        pointerView?.setReducedMotion(value)
        if value { animationTimer?.invalidate(); animationTimer = nil }
        if ownership.followsHardware { followHardwarePointer() }
        applyVisibility()
    }

    /// Only the native mouse controller takes this lease. Keyboard-only game
    /// markers and visual annotations must leave the user's arrow alone.
    func setSystemCursorCovered(_ covered: Bool) {
        coversSystemCursor = covered
        updateSystemCursorCoverage()
    }

    private func updateSystemCursorCoverage() {
        let shouldHide = coversSystemCursor && ownership.actionOwned && ownership.mayPresent
            && preferences.controlMode.showsAssistantPointer && active && panel?.isVisible == true
        guard shouldHide != systemCursorHidden else { return }
        if shouldHide { NSCursor.hide() } else { NSCursor.unhide() }
        systemCursorHidden = shouldHide
    }

    func setCanvasDrawing(_ drawing: Bool) {
        guard ownership.canvasDrawing != drawing else { return }
        ownership.canvasDrawing = drawing
        if !drawing, ownership.followsHardware { returnToCompanion() }
        applyVisibility()
    }

    func setUserPointing(_ pointing: Bool) {
        ownership.userPointing = pointing
        if pointing { applyVisibility() }
        else if !ownership.actionOwned, ownership.enabled { returnToCompanion() }
        else { applyVisibility() }
    }

    func configure(preferences: AICursorPreferences, language: AppLanguage = .english) {
        guard self.preferences != preferences || self.language != language else { return }
        self.preferences = preferences
        self.language = language
        pointerView?.configure(preferences: preferences)
        updateLayout()
        if ownership.followsHardware { followHardwarePointer() }
        applyVisibility()
    }

    func begin(at point: CGPoint, reducedMotion: Bool = false) {
        ownership.actionOwned = true
        followTarget = nil
        self.reducedMotion = reducedMotion
        installLifecycleObservers()
        phase = .idle
        // A new input lease starts at its actual input position. Reusing the
        // previous task's last point produced a one-frame teleport on screen.
        ensurePanel(at: point)
        move(to: point)
        pointerView?.setReducedMotion(reducedMotion)
        pointerView?.setPhase(.idle)
        applyVisibility()
    }

    private func ensurePanel(at point: CGPoint) {
        guard panel == nil else { active = true; return }
        departingPanel?.orderOut(nil)
        departingPanel = nil
        active = true
        refreshDisplays()
        let view = AIPointerView(frame: CGRect(x: 0, y: 0, width: 54, height: 58))
        view.configure(preferences: preferences)
        view.present(reducedMotion: reducedMotion)
        let window = DesktopFeedbackPanel(frame: view.bounds)
        window.contentView = view
        panel = window
        pointerView = view
        move(to: point)
        applyVisibility()
        startAnimationIfNeeded()
    }

    func move(to point: CGPoint) {
        guard active, point.x.isFinite, point.y.isFinite else { return }
        if let previous = position, previous != point {
            pointerView?.noteMotion(delta: CGPoint(x: point.x - previous.x, y: point.y - previous.y))
        }
        position = point
        updateLayout()
        startAnimationIfNeeded()
    }

    func drive(to point: CGPoint) {
        if phase == .idle || phase == .moving { setPhase(.moving) }
        move(to: point)
    }

    func setPhase(_ next: DesktopCursorPhase) {
        guard active, phase != next else { return }
        phase = next
        pointerView?.setPhase(next)
        startAnimationIfNeeded()
    }

    /// One restrained body gesture at the exact virtual target; never input.
    func indicate() {
        guard active else { return }
        setPhase(.idle)
        pointerView?.indicate()
        startAnimationIfNeeded()
    }

    /// Captions describe real actions or already available speech text. They
    /// do not schedule fake word timings or make a network request.
    func showCaption(text: String, kind: AICursorCaptionKind = .action) {
        captionTimer?.invalidate()
        captionTimer = nil
        captionGeneration = UUID()
        caption = AICursorCaptionPolicy.text(text)
        updateLayout()
        pointerView?.revealCaption()
        startAnimationIfNeeded()
        guard active, !caption.isEmpty else { return }
        let token = captionGeneration
        let timer = Timer(timeInterval: AICursorCaptionPolicy.duration(for: kind), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.captionGeneration == token else { return }
                self.clearCaption()
            }
        }
        captionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func setSpeaking(_ speaking: Bool) {
        pointerView?.setSpeaking(speaking)
        startAnimationIfNeeded()
    }

    func clearCaption() {
        captionGeneration = UUID()
        captionTimer?.invalidate(); captionTimer = nil
        guard active, !reducedMotion, !caption.isEmpty else {
            caption = ""
            updateLayout()
            return
        }
        pointerView?.fadeCaption()
        startAnimationIfNeeded()
        let token = captionGeneration
        let timer = Timer(timeInterval: 0.18, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.captionGeneration == token else { return }
                self.caption = ""
                self.captionTimer = nil
                self.updateLayout()
            }
        }
        captionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func suspend() {
        ownership.suspensionDepth += 1
        let wasVisible = panel?.isVisible == true || departingPanel?.isVisible == true
        panel?.orderOut(nil)
        departingPanel?.orderOut(nil)
        animationTimer?.invalidate(); animationTimer = nil
        updateSystemCursorCoverage()
        if wasVisible { CATransaction.flush() }
    }
    func resume() {
        ownership.suspensionDepth = max(0, ownership.suspensionDepth - 1)
        if ownership.followsHardware { followHardwarePointer() }
        applyVisibility()
    }

    func end(immediate: Bool = true) {
        ownership.actionOwned = false
        coversSystemCursor = false
        updateSystemCursorCoverage()
        pointerView?.setSpeaking(false)
        if ownership.enabled { returnToCompanion(); return }
        hide(immediate: immediate)
    }

    private func hide(immediate: Bool) {
        active = false
        coversSystemCursor = false
        updateSystemCursorCoverage()
        followTarget = nil
        phase = .idle
        animationTimer?.invalidate(); animationTimer = nil
        captionTimer?.invalidate(); captionTimer = nil
        captionGeneration = UUID()
        caption = ""
        departingPanel?.orderOut(nil); departingPanel = nil
        let window = panel
        panel = nil
        pointerView = nil
        guard let window else { return }
        guard !immediate, !reducedMotion else { window.orderOut(nil); return }
        departingPanel = window
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            window.animator().alphaValue = 0
        } completionHandler: { [weak self, weak window] in
            Task { @MainActor in
                guard let self, let window, self.departingPanel === window else { return }
                window.orderOut(nil)
                self.departingPanel = nil
            }
        }
    }

    private func startAnimationIfNeeded() {
        guard preferences.controlMode.showsAssistantPointer, active, ownership.mayPresent,
              !reducedMotion, animationTimer == nil else { return }
        lastAnimationTime = ProcessInfo.processInfo.systemUptime
        let interval = ownership.followsHardware ? 1.0 / 30 : CanvasPresentationPolicy.frameInterval(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let orbiting = self.ownership.followsHardware && (self.thinking || self.preferences.style == .bird) && self.orbitAnchor != nil
                if orbiting, let anchor = self.orbitAnchor {
                    self.followTarget = AICursorCompanionPolicy.orbit(around: anchor.mouse, display: anchor.display,
                        scale: self.preferences.size.scale, time: now)
                }
                var following = false
                if self.ownership.followsHardware, let target = self.followTarget, let position = self.position {
                    let next = AICursorCompanionPolicy.step(from: position, toward: target,
                        elapsed: now - self.lastAnimationTime, reducedMotion: self.reducedMotion)
                    self.move(to: next.position)
                    following = !next.settled
                    if next.settled { self.followTarget = nil; self.setPhase(.idle) }
                }
                let posing = self.pointerView?.advance(now: now, elapsed: now - self.lastAnimationTime) == true
                self.lastAnimationTime = now
                guard self.active, self.ownership.mayPresent, following || posing || orbiting else {
                    self.animationTimer?.invalidate(); self.animationTimer = nil
                    return
                }
            }
        }
        animationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func returnToCompanion() {
        captionTimer?.invalidate(); captionTimer = nil
        captionGeneration = UUID()
        caption = ""
        setPhase(.idle)
        followHardwarePointer()
        updateLayout()
        applyVisibility()
    }

    private func followHardwarePointer() {
        guard ownership.followsHardware else { return }
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x, y: CGDisplayBounds(CGMainDisplayID()).height - mouse.y)
        if !displayBounds.contains(where: { $0.contains(point) }) { refreshDisplays() }
        guard let display = displayBounds.first(where: { $0.contains(point) }) else { return }
        orbitAnchor = (point, display)
        let target = !reducedMotion && preferences.style == .bird
            ? AICursorCompanionPolicy.orbit(around: point, display: display, scale: preferences.size.scale,
                                            time: ProcessInfo.processInfo.systemUptime)
            : AICursorCompanionPolicy.target(for: point, display: display, scale: preferences.size.scale)
        let needsInitialPosition = panel == nil || (position.map { !display.contains($0) } ?? true)
        ensurePanel(at: target)
        if reducedMotion || needsInitialPosition { followTarget = nil; move(to: target); setPhase(.idle) }
        else if position != target { followTarget = target; setPhase(.moving); startAnimationIfNeeded() }
        applyVisibility()
    }

    private func applyVisibility() {
        guard preferences.controlMode.showsAssistantPointer, active, ownership.mayPresent else {
            panel?.orderOut(nil); departingPanel?.orderOut(nil)
            animationTimer?.invalidate(); animationTimer = nil
            updateSystemCursorCoverage()
            return
        }
        if panel?.isVisible != true { panel?.orderFrontRegardless() }
        updateSystemCursorCoverage()
        startAnimationIfNeeded()
    }

    private func installMouseMonitors() {
        guard mouseMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.followHardwarePointer() }
        }) { mouseMonitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.followHardwarePointer() }
            return event
        }) { mouseMonitors.append(monitor) }
    }

    private func installLifecycleObservers() {
        guard workspaceObservers.isEmpty else { return }
        locked = DesktopPermissions.screenLocked
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.asleep = true; self?.updateEnvironment() }
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.asleep = false; self?.locked = DesktopPermissions.screenLocked
                    self?.refreshDisplays(); self?.updateEnvironment()
                }
            })
        }
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            lockObservers.append(DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.locked = locked; self?.updateEnvironment() }
                })
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshDisplays(); self?.followHardwarePointer() }
            }
        updateEnvironment()
    }

    private func updateEnvironment() {
        ownership.environmentAvailable = !asleep && !locked
        if ownership.followsHardware { followHardwarePointer() }
        applyVisibility()
    }

    private func refreshDisplays() {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        displayBounds = NSScreen.screens.map { CGRect(x: $0.frame.minX, y: mainHeight - $0.frame.maxY,
                                                      width: $0.frame.width, height: $0.frame.height) }
    }

    private func updateLayout() {
        guard active, let point = position, let panel, let pointerView else { return }
        if !displayBounds.contains(where: { $0.contains(point) }) { refreshDisplays() }
        let display = displayBounds.first(where: { $0.contains(point) }) ?? CGDisplayBounds(CGMainDisplayID())
        let visibleCaption = preferences.showsCaptions ? caption : ""
        let width = visibleCaption.isEmpty ? nil : Optional(min(220, ceil((visibleCaption as NSString)
            .size(withAttributes: [.font: AIPointerView.captionFont]).width) + 18))
        let layout = AICursorPresentationLayout.make(at: point, display: display,
                                                    scale: preferences.size.scale, captionWidth: width)
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let frame = CGRect(x: layout.frame.minX, y: mainHeight - layout.frame.maxY,
                           width: layout.frame.width, height: layout.frame.height)
        pointerView.apply(layout: layout, caption: visibleCaption)
        if panel.frame.size == frame.size { panel.setFrameOrigin(frame.origin) }
        else { panel.setFrame(frame, display: true) }
    }
}

@MainActor
final class AIPointerView: NSView {
    static let bird: NSImage? = {
        var url = Bundle.main.url(forResource: "DoppikoCursor", withExtension: "png")
        #if SWIFT_PACKAGE
        if url == nil { url = Bundle.module.url(forResource: "DoppikoCursor", withExtension: "png", subdirectory: "Resources") }
        #endif
        return url.flatMap { NSImage(contentsOf: $0) }
    }()
    private static func pigment(_ image: CGImage?) -> NSColor {
        guard let image, let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return .white }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let alpha = CGFloat(bytes[3])
        guard alpha > 0 else { return .white }
        return NSColor(srgbRed: CGFloat(bytes[0])/alpha, green: CGFloat(bytes[1])/alpha,
                       blue: CGFloat(bytes[2])/alpha, alpha: 1)
    }
    private static let glassPigment = pigment(DoppikoMarker.image)
    private static let birdPigment = pigment(bird?.cgImage(forProposedRect: nil, context: nil, hints: nil))
    static let captionFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    private var preferences = AICursorPreferences()
    fileprivate var tip = CGPoint(x: 8, y: 8)
    private var caption = ""
    private var captionFrame: CGRect?
    private var captionTargetOpacity: CGFloat = 0
    private var reducedMotion = false
    private var phase: DesktopCursorPhase = .idle
    private var pose = AICursorRenderPose()
    private var motes: [(offset: CGPoint, born: TimeInterval)] = []
    private var targetLean: CGFloat = 0
    private var lastMovement: TimeInterval = 0
    private var releaseUntil: TimeInterval = 0
    private var indicationStartedAt: TimeInterval?
    private var speechStartedAt: TimeInterval?
    private var landedAt: TimeInterval?
    override var isFlipped: Bool { true }

    /// A canvas nib is ordinary clipped window content. It remains attached to
    /// its stroke even when another Doppiko window owns keyboard focus.
    func showCanvasNib(at point: CGPoint, preferences: AICursorPreferences,
                       drawing: Bool, elapsed: TimeInterval) {
        let previous = frame.origin
        configure(preferences: preferences)
        setReducedMotion(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        tip = CGPoint(x: 6, y: 6)
        frame = CGRect(x: point.x - 6, y: point.y - 6,
                       width: 40 * preferences.size.scale + 12, height: 44 * preferences.size.scale + 12)
        pose.visibility = 1
        setPhase(drawing ? .dragging : .moving)
        noteMotion(delta: CGPoint(x: frame.minX - previous.x, y: frame.minY - previous.y))
        _ = advance(now: ProcessInfo.processInfo.systemUptime, elapsed: elapsed)
        // This view is the drawing tool inside the canvas. Desktop mouse
        // appearance only controls the floating pointer outside this document.
        isHidden = false
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(preferences: AICursorPreferences) {
        guard self.preferences != preferences else { return }
        self.preferences = preferences
        needsDisplay = true
    }
    func apply(layout: AICursorPresentationLayout, caption: String) {
        let changed = tip != layout.tip || captionFrame != layout.captionFrame || self.caption != caption
        tip = layout.tip
        captionFrame = layout.captionFrame
        self.caption = caption
        if caption.isEmpty { pose.captionOpacity = 0; captionTargetOpacity = 0 }
        frame.size = layout.frame.size
        if changed { needsDisplay = true }
    }
    func present(reducedMotion: Bool) {
        self.reducedMotion = reducedMotion
        pose = AICursorRenderPose(scale: reducedMotion ? 1 : 0.94,
                                  visibility: reducedMotion ? 1 : 0)
        needsDisplay = true
    }
    func setReducedMotion(_ value: Bool) {
        guard reducedMotion != value else { return }
        reducedMotion = value
        if value {
            pose = AICursorRenderPose(captionOpacity: captionTargetOpacity)
            targetLean = 0
            indicationStartedAt = nil
        }
        needsDisplay = true
    }
    func revealCaption() {
        captionTargetOpacity = 1
        if reducedMotion { pose.captionOpacity = 1 }
        needsDisplay = true
    }
    func fadeCaption() { captionTargetOpacity = 0 }
    func setSpeaking(_ speaking: Bool) {
        if speaking {
            if speechStartedAt == nil { speechStartedAt = ProcessInfo.processInfo.systemUptime }
        } else {
            speechStartedAt = nil
        }
    }
    func setPhase(_ next: DesktopCursorPhase) {
        if (phase == .pressed || phase == .dragging) && next == .idle && !reducedMotion {
            releaseUntil = ProcessInfo.processInfo.systemUptime + 0.10
        }
        if next == .idle && phase != .idle && !reducedMotion { landedAt = ProcessInfo.processInfo.systemUptime }
        phase = next
        if reducedMotion { pose.scale = 1; pose.stretch = 1; pose.lean = 0 }
        needsDisplay = true
    }
    func indicate() {
        targetLean = 0
        lastMovement = 0
        indicationStartedAt = reducedMotion ? nil : ProcessInfo.processInfo.systemUptime
        needsDisplay = true
    }
    func noteMotion(delta: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        motes = motes.compactMap {
            let offset = CGPoint(x: $0.offset.x-delta.x, y: $0.offset.y-delta.y)
            return now-$0.born < 0.32 && hypot(offset.x, offset.y) < 36 ? (offset, $0.born) : nil
        }
        if !reducedMotion, phase == .moving || phase == .dragging,
           hypot(delta.x, delta.y) > 0.6, now-(motes.last?.born ?? 0) > 0.027 {
            motes.append((.zero, now))
        }
        targetLean = reducedMotion ? 0 : DesktopMotion.cursorLean(delta: delta)
        lastMovement = ProcessInfo.processInfo.systemUptime
    }
    @discardableResult func advance(now: TimeInterval, elapsed: TimeInterval) -> Bool {
        guard !reducedMotion else { return false }
        motes.removeAll { now-$0.born >= 0.32 }
        var targetScale: CGFloat
        switch phase {
        case .pressed: targetScale = 0.88
        case .dragging: targetScale = 0.94
        case .idle, .moving: targetScale = now < releaseUntil ? 1.035 : 1
        }
        var desiredLean: CGFloat = now - lastMovement < 0.08 ? targetLean : 0
        var indicating = false
        if let startedAt = indicationStartedAt {
            let pose = AICursorPointPolicy.pose(elapsed: now - startedAt, reducedMotion: reducedMotion)
            targetScale *= pose.scale
            desiredLean += pose.lean
            indicating = pose.animating
            if !indicating { indicationStartedAt = nil }
        }
        let stretch: CGFloat = phase == .pressed ? 0.955 : phase == .dragging ? 1.025 : 1
        let landingAge = landedAt.map { now - $0 } ?? 1
        let onLanding = preferences.style == .cursor && landingAge < 0.26
        if !onLanding { landedAt = nil }
        let speaking = preferences.style == .cursor && speechStartedAt != nil
        var face = EchoPose()
        if preferences.style == .cursor {
            switch phase {
            case .idle: face.offset = indicating ? 0.7 : 0
            case .moving: face.offset = 0.85
            case .pressed: face.offset = -1
            case .dragging: face.offset = -0.65
            }
            face.squeeze = phase == .pressed ? 0.85 : EchoPose.landingPulse(at: landingAge)
            if let start = speechStartedAt { face.voiceLevel = EchoPose.voice(at: now - start) }
        }
        let target = AICursorRenderPose(scale: targetScale, stretch: stretch, lean: desiredLean,
                                        captionOpacity: captionTargetOpacity, character: face)
        let settling = pose.advance(toward: target, elapsed: elapsed)
        needsDisplay = true
        return !motes.isEmpty || speaking || onLanding || indicating || settling || now < releaseUntil || (now - lastMovement < 0.08 && abs(targetLean) > 0.0005)
    }
    func showPreview(phase: DesktopCursorPhase, language: AppLanguage = .english) {
        self.phase = phase
        reducedMotion = true
        pose = AICursorRenderPose(scale: phase == .pressed ? 0.88 : phase == .dragging ? 0.94 : 1,
                                  stretch: phase == .pressed ? 0.955 : phase == .dragging ? 1.025 : 1,
                                  lean: phase == .moving ? 0.08 : 0, captionOpacity: 1)
        tip = CGPoint(x: 8, y: 5)
        captionFrame = preferences.showsCaptions ? CGRect(x: 47, y: 14, width: max(0, bounds.width - 49), height: 22) : nil
        caption = language.text("On it", "Сейчас")
        captionTargetOpacity = 1
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        if !reducedMotion {
            let now = ProcessInfo.processInfo.systemUptime
            if let start = indicationStartedAt {
                let progress = min(1, max(0, (now - start) / AICursorPointPolicy.indicationDuration))
                let radius = (4 + 9 * progress) * preferences.size.scale
                let pigment = preferences.style == .bird ? Self.birdPigment : Self.glassPigment
                context.setStrokeColor(pigment.withAlphaComponent(0.55 * sin(.pi * progress)).cgColor)
                context.setLineWidth(1.25)
                context.strokeEllipse(in: CGRect(x: tip.x - radius, y: tip.y - radius,
                                                 width: 2 * radius, height: 2 * radius))
            }
            for mote in motes {
                let life = max(0, 1-(now-mote.born)/0.32)
                let r = (0.65 + 1.1*life) * preferences.size.scale
                let x = tip.x + mote.offset.x, y = tip.y + mote.offset.y
                let pigment: NSColor = preferences.style == .bird ? Self.birdPigment :
                    (preferences.style == .cursor ? Self.glassPigment : .white)
                let envelope = life*life
                context.setFillColor(pigment.withAlphaComponent(0.13*envelope).cgColor)
                context.fillEllipse(in: CGRect(x: x-2*r, y: y-2*r, width: 4*r, height: 4*r))
                context.setFillColor(pigment.withAlphaComponent(0.86*envelope).cgColor)
                context.fillEllipse(in: CGRect(x: x-r, y: y-r, width: 2*r, height: 2*r))
            }
        }
        context.concatenate(DesktopCursorGlyph.transform(anchor: tip,
            scale: pose.scale * preferences.size.scale, stretch: pose.stretch, lean: pose.lean))
        context.setAlpha(pose.visibility)
        if preferences.style == .dot {
            context.setShadow(offset: CGSize(width: 0, height: 0.7), blur: 2,
                              color: NSColor.black.withAlphaComponent(0.25).cgColor)
            context.setFillColor(NSColor(white: phase == .pressed ? 0.77 : 0.98, alpha: 1).cgColor)
            context.setStrokeColor(NSColor(white: 0.05, alpha: 0.75).cgColor)
            context.setLineWidth(0.75)
            // The dot's centre, rather than its outside edge, is the hotspot.
            context.addEllipse(in: CGRect(x: -4, y: -4, width: 8, height: 8))
            context.drawPath(using: .fillStroke)
        } else if preferences.style == .cursor {
            DoppikoMarker.draw(in: context, pose: pose.character)
        } else if preferences.style == .bird, let bird = Self.bird {
            bird.draw(in: CGRect(x: -1.4, y: -2.2, width: 31, height: 30.42), from: .zero,
                      operation: .sourceOver, fraction: 1, respectFlipped: true,
                      hints: [.interpolation: NSImageInterpolation.high.rawValue])
        } else {
            context.setShadow(offset: CGSize(width: 0, height: 1),
                              blur: preferences.style == .soft ? 3 : 2,
                              color: NSColor.black.withAlphaComponent(preferences.style == .soft ? 0.22 : 0.32).cgColor)
            context.addPath(DesktopCursorGlyph.body)
            context.setLineJoin(.round)
            context.setLineWidth(0.7)
            context.setFillColor(NSColor(white: phase == .pressed ? 0.87 : preferences.style == .soft ? 0.93 : 0.99,
                                         alpha: 1).cgColor)
            // A quiet contrast edge keeps the arrow readable on white pages
            // without the previous thick halo or coloured outline.
            context.setStrokeColor(NSColor(white: 0.09, alpha: preferences.style == .soft ? 0.58 : 0.82).cgColor)
            context.drawPath(using: .fillStroke)
            context.setShadow(offset: .zero, blur: 0, color: nil)
            context.addPath(DesktopCursorGlyph.fold)
            context.setFillColor(NSColor(white: preferences.style == .soft ? 0.80 : 0.82, alpha: 1).cgColor)
            context.fillPath()
            context.setFillColor(NSColor(white: 0.19, alpha: 0.94).cgColor)
            for x in [CGFloat(4.2), 9.2] {
                context.fillEllipse(in: CGRect(x: x, y: 11, width: 2, height: phase == .pressed ? 1.2 : 3.2))
            }
        }
        context.restoreGState()
        if !caption.isEmpty, let captionFrame {
            let capsule = NSBezierPath(roundedRect: captionFrame, xRadius: 11, yRadius: 11)
            NSColor(white: 0.07, alpha: pose.visibility * pose.captionOpacity * 0.90).setFill()
            capsule.fill()
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.alignment = .center
            (caption as NSString).draw(in: captionFrame.insetBy(dx: 8, dy: 4), withAttributes: [
                .font: Self.captionFont, .foregroundColor: NSColor(white: 0.97, alpha: pose.visibility * pose.captionOpacity),
                .paragraphStyle: paragraph
            ])
        }
    }
}

/// Static, local settings preview: no event posting, cursor polling or timer.
struct AICursorPreview: NSViewRepresentable {
    var preferences: AICursorPreferences
    var language: AppLanguage = .english
    func makeNSView(context: Context) -> NSView {
        AIPointerView(frame: CGRect(x: 0, y: 0, width: 156, height: 48))
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? AIPointerView else { return }
        view.configure(preferences: preferences)
        view.showPreview(phase: .idle, language: language)
    }
}

/// Render only owned views. This never posts input or changes system cursors.
@MainActor
func writeAIPointerPreview(to url: URL) throws {
    let frame = CGRect(x: 0, y: 0, width: 360, height: 94)
    let sheet = NSView(frame: frame)
    let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = sheet
    defer { window.orderOut(nil); window.close() }
    for (index, white) in [CGFloat(0.12), 0.94].enumerated() {
        let panel = NSView(frame: CGRect(x: index * 180, y: 0, width: 180, height: 94))
        panel.wantsLayer = true
        panel.layer?.backgroundColor = NSColor(white: white, alpha: 1).cgColor
        sheet.addSubview(panel)
        let system = NSImageView(image: NSCursor.arrow.image)
        system.frame = CGRect(origin: CGPoint(x: 63, y: 40), size: NSCursor.arrow.image.size)
        panel.addSubview(system)
        let pointer = AIPointerView(frame: CGRect(x: 82, y: 26, width: 48, height: 35))
        pointer.configure(preferences: .init(showsCaptions: false))
        pointer.showPreview(phase: .idle)
        panel.addSubview(pointer)
    }
    sheet.layoutSubtreeIfNeeded()
    guard let bitmap = sheet.bitmapImageRepForCachingDisplay(in: frame) else {
        throw NSError(domain: "Doppiko.CursorPreview", code: 1)
    }
    sheet.cacheDisplay(in: frame, to: bitmap)
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "Doppiko.CursorPreview", code: 2)
    }
    try data.write(to: url, options: .atomic)
}

/// Short, compositor-faded strokes. Geometry is deliberately independent of
/// the dense gesture record sent to the model: visual ink can disappear while
/// a completed circle remains available as pointing context.
@MainActor
final class DesktopGestureFeedback {
    private var panel: DesktopFeedbackPanel?
    private var renderer: GestureTrailRenderer?
    private var trail = GestureTrail()
    private var cleanupTimer: Timer?
    private var screenFrame = CGRect.zero
    private var active = false
    private var reducedMotion = false
    private var suspensionDepth = 0
    var isVisible: Bool { panel?.isVisible == true }

    deinit { cleanupTimer?.invalidate() }

    func begin(reducedMotion: Bool = false) {
        end()
        let screens = NSScreen.screens.map(\.frame)
        guard let first = screens.first else { return }
        screenFrame = screens.dropFirst().reduce(first) { $0.union($1) }
        self.reducedMotion = reducedMotion
        let host = GestureTrailHostView(frame: CGRect(origin: .zero, size: screenFrame.size))
        let nextRenderer = GestureTrailRenderer()
        nextRenderer.layer.frame = host.bounds
        host.layer?.addSublayer(nextRenderer.layer)
        let window = DesktopFeedbackPanel(frame: screenFrame)
        window.contentView = host
        panel = window
        renderer = nextRenderer
        active = true
        window.orderFrontRegardless()
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(at: ProcessInfo.processInfo.systemUptime) }
        }
        cleanupTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func update(point: CGPoint, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard active else { return }
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let local = CGPoint(x: point.x - screenFrame.minX,
                            y: mainHeight - point.y - screenFrame.minY)
        if trail.append(point: local, at: time) { refresh(at: time) }
    }

    /// Normal key release lets each stroke finish its own remaining fade.
    func finish() {
        active = false
        refresh(at: ProcessInfo.processInfo.systemUptime)
    }

    /// Balanced capture suspension includes a tail which is already fading.
    func suspend() {
        suspensionDepth += 1
        let wasVisible = panel?.isVisible == true
        panel?.orderOut(nil)
        if wasVisible { CATransaction.flush() }
    }
    func resume() {
        suspensionDepth = max(0, suspensionDepth - 1)
        guard suspensionDepth == 0 else { return }
        refresh(at: ProcessInfo.processInfo.systemUptime)
        if active || !trail.chunks(at: ProcessInfo.processInfo.systemUptime).isEmpty {
            panel?.orderFrontRegardless()
        }
    }

    /// Esc, cancellation, a new hold and application exit clear immediately.
    func end() {
        let hadPresentation = panel != nil || renderer != nil
        active = false
        cleanupTimer?.invalidate(); cleanupTimer = nil
        panel?.orderOut(nil)
        renderer?.clear()
        if hadPresentation { CATransaction.flush() }
        panel = nil; renderer = nil
        trail.clear()
        suspensionDepth = 0
    }

    private func refresh(at now: TimeInterval) {
        trail.prune(at: now)
        let chunks = trail.chunks(at: now)
        guard active || !chunks.isEmpty else { end(); return }
        renderer?.update(chunks: chunks, at: now, reducedMotion: reducedMotion)
    }
}

@MainActor
private final class GestureTrailHostView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    required init?(coder: NSCoder) { nil }
}

/// Pooled, small Core Animation surfaces give the trail a 60 Hz fade without
/// redrawing a display-sized bitmap or reblurring the whole path every frame.
/// Static previews use this exact renderer, with age-driven model opacity.
@MainActor
final class GestureTrailRenderer {
    let layer = CALayer()
    private final class Stroke {
        let container = CALayer()
        let particles = CAShapeLayer()
        let contrast = CAShapeLayer()
        let core = CAShapeLayer()
        var curves: [GestureTrailCurve] = []
        var animated = false
        init() {
            container.addSublayer(particles)
            container.addSublayer(contrast)
            container.addSublayer(core)
            for shape in [contrast, core] {
                shape.fillColor = nil
                shape.lineCap = .round
                shape.lineJoin = .round
                shape.allowsEdgeAntialiasing = true
            }
        }
    }
    private var strokes: [Int64: Stroke] = [:]
    private var recycled: [Stroke] = []
    var layerCount: Int { strokes.count }

    func update(chunks: [GestureTrailChunk], at now: TimeInterval,
                animated: Bool = true, reducedMotion: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let visible = chunks.filter { !$0.curves.isEmpty && GestureTrail.opacity(age: now - $0.born) > 0 }
        let ids = Set(visible.map(\.id))
        for id in Array(strokes.keys) where !ids.contains(id) {
            if let stroke = strokes.removeValue(forKey: id) {
                stroke.container.removeFromSuperlayer()
                stroke.container.removeAllAnimations()
                stroke.curves = []
                stroke.animated = false
                if recycled.count < 8 { recycled.append(stroke) }
            }
        }
        for chunk in visible {
            let fresh = strokes[chunk.id] == nil
            let stroke = strokes[chunk.id] ?? recycled.popLast() ?? Stroke()
            if fresh {
                strokes[chunk.id] = stroke
                layer.addSublayer(stroke.container)
            }
            if fresh || stroke.curves != chunk.curves {
                stroke.curves = chunk.curves
                let globalPath = CGMutablePath()
                for (index, curve) in chunk.curves.enumerated() {
                    if index == 0 || globalPath.currentPoint != curve.start { globalPath.move(to: curve.start) }
                    globalPath.addQuadCurve(to: curve.end, control: curve.control)
                }
                let box = globalPath.boundingBoxOfPath.insetBy(dx: -14, dy: -14)
                guard !box.isNull, !box.isInfinite, box.width > 0, box.height > 0 else { continue }
                stroke.container.frame = box
                var offset = CGAffineTransform(translationX: -box.minX, y: -box.minY)
                let localPath = globalPath.copy(using: &offset)
                let scale = NSScreen.main?.backingScaleFactor ?? 2
                stroke.container.shouldRasterize = true
                stroke.container.rasterizationScale = scale
                for shape in [stroke.contrast, stroke.core] {
                    shape.frame = stroke.container.bounds
                    shape.contentsScale = scale
                    shape.path = localPath
                }
                stroke.contrast.strokeColor = NSColor.black.withAlphaComponent(0.22).cgColor
                stroke.contrast.lineWidth = 2.9
                stroke.contrast.shadowColor = NSColor.black.cgColor
                stroke.contrast.shadowOpacity = 0.15
                stroke.contrast.shadowRadius = 1.25
                stroke.contrast.shadowOffset = CGSize(width: 0, height: 0.5)
                stroke.contrast.shadowPath = localPath?.copy(strokingWithWidth: 2.9, lineCap: .round, lineJoin: .round, miterLimit: 1)
                stroke.core.strokeColor = NSColor(white: 0.98, alpha: 1).cgColor
                let dust = CGMutablePath()
                for (i,curve) in chunk.curves.enumerated() where i % 3 == 0 {
                    let angle = Double(chunk.id % 97) * 2.4 + Double(i)
                    let x = curve.end.x - box.minX + CGFloat(cos(angle)) * 4
                    let y = curve.end.y - box.minY + CGFloat(sin(angle)) * 4
                    dust.addEllipse(in:CGRect(x:x,y:y,width:1.65,height:1.65))
                }
                stroke.particles.frame = stroke.container.bounds
                stroke.particles.path = dust
                stroke.particles.fillColor = NSColor(white:0.98,alpha:0.62).cgColor
                stroke.particles.shadowColor = NSColor.black.cgColor
                stroke.particles.shadowOpacity = 0.44
                stroke.particles.shadowRadius = 2
                stroke.particles.shadowOffset = CGSize(width:0,height:-1)
                stroke.particles.shadowPath = dust
                stroke.core.lineWidth = 1.35
                stroke.core.shadowColor = NSColor.white.cgColor
                stroke.core.shadowRadius = 3.5
                stroke.core.shadowOffset = .zero
                stroke.core.shadowPath = localPath?.copy(strokingWithWidth: 1.8, lineCap: .round, lineJoin: .round, miterLimit: 1)
            }
            stroke.particles.isHidden = reducedMotion
            let glowOpacity: Float = reducedMotion ? 0 : 0.30
            if stroke.core.shadowOpacity != glowOpacity { stroke.core.shadowOpacity = glowOpacity }
            if animated {
                if fresh || !stroke.animated {
                    stroke.container.opacity = 0
                    let animation = CAKeyframeAnimation(keyPath: "opacity")
                    animation.values = [1, 1, 0]
                    animation.keyTimes = [0, NSNumber(value: GestureTrail.linger / GestureTrail.lifetime), 1]
                    animation.duration = GestureTrail.lifetime
                    animation.beginTime = stroke.container.convertTime(CACurrentMediaTime(), from: nil) - max(0, now - chunk.born)
                    animation.timingFunctions = [.init(name: .linear), .init(controlPoints: Float(1.0 / 3), 0, Float(2.0 / 3), 1)]
                    animation.fillMode = .backwards
                    stroke.container.add(animation, forKey: "trail-fade")
                }
            } else {
                stroke.container.removeAnimation(forKey: "trail-fade")
                stroke.container.opacity = Float(GestureTrail.opacity(age: now - chunk.born))
            }
            stroke.animated = animated
        }
    }

    func clear() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        strokes.values.forEach { $0.container.removeFromSuperlayer() }
        strokes.removeAll()
        recycled.removeAll()
        CATransaction.commit()
    }
}

struct ScreenDrawing { let shape: String; let points: [CGPoint]; let text: String }

/// A single progress clock controls both the real painted path and its nib.
@MainActor
final class DrawingStrokeProgress {
    private let strokes: [CAShapeLayer]
    private let label: CATextLayer?
    private let textMask: CALayer?
    private let textWidth: CGFloat
    let trace: [CGPoint]
    init(strokes: [CAShapeLayer], label: CATextLayer?, trace: [CGPoint], textMask: CALayer? = nil, textWidth: CGFloat = 0) {
        self.strokes = strokes; self.label = label; self.trace = trace
        self.textMask = textMask; self.textWidth = textWidth
    }
    func set(_ value: Double) {
        let progress = min(1, max(0, value.isFinite ? value : 0))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for stroke in strokes { stroke.strokeEnd = CGFloat(progress) }
        if let textMask {
            textMask.frame.size.width = textWidth * CGFloat(progress)
            label?.opacity = 1
        } else { label?.opacity = Float(min(1, progress * 5)) }
        CATransaction.commit()
        CATransaction.flush()
    }
}

@MainActor
final class DrawingPanel: NSPanel {
    let drawingView: DrawingView
    init(frame: CGRect) {
        drawingView = DrawingView(frame: CGRect(origin: .zero, size: frame.size))
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        isReleasedWhenClosed = false
        contentView = drawingView
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Drawing layers animate the real vector stroke rather than flashing a full
/// outline. There is no repeating timer or glow after the stroke completes.
@MainActor
final class DrawingView: NSView {
    private var groups: [CALayer] = []
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    required init?(coder: NSCoder) { return nil }

    @discardableResult
    func add(_ drawing: ScreenDrawing, animated: Bool, manualProgress: Bool = false) -> DrawingStrokeProgress? {
        if drawing.shape == "text" { return addText(drawing, manualProgress: manualProgress) }
        let trace = DesktopDrawingGeometry.trace(shape: drawing.shape, points: drawing.points)
        guard let first = drawing.points.first, let start = trace.first, trace.count > 1, let layer else { return nil }
        let group = CALayer()
        group.frame = bounds
        layer.addSublayer(group)
        groups.append(group)
        if groups.count > 32 { groups.removeFirst().removeFromSuperlayer() }
        func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: bounds.height - p.y) }
        let path = CGMutablePath()
        path.move(to: local(start))
        for point in trace.dropFirst() { path.addLine(to: local(point)) }
        var strokes: [CAShapeLayer] = []
        var textLayer: CATextLayer?
        for (width, color) in [(CGFloat(3), NSColor.black.withAlphaComponent(0.45)),
                               (CGFloat(1.7), NSColor(white: 0.97, alpha: 0.96))] {
            let stroke = CAShapeLayer()
            stroke.frame = bounds
            stroke.path = path
            stroke.fillColor = nil
            stroke.strokeColor = color.cgColor
            stroke.lineWidth = width
            stroke.lineCap = .round
            stroke.lineJoin = .round
            stroke.strokeEnd = manualProgress ? 0 : 1
            group.addSublayer(stroke)
            strokes.append(stroke)
            if animated && !manualProgress {
                let animation = CABasicAnimation(keyPath: "strokeEnd")
                animation.fromValue = 0
                animation.toValue = 1
                animation.duration = 0.24
                animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                stroke.add(animation, forKey: "write")
            }
        }
        if !drawing.text.isEmpty {
            let font = NSFont.systemFont(ofSize: 12, weight: .medium)
            let attributed = NSAttributedString(string: drawing.text, attributes: [.font: font, .foregroundColor: NSColor(white: 0.97, alpha: 1)])
            let label = CATextLayer()
            label.string = attributed
            label.contentsScale = window?.backingScaleFactor ?? 2
            label.truncationMode = .end
            label.alignmentMode = .center
            label.backgroundColor = NSColor(white: 0.07, alpha: 0.82).cgColor
            label.cornerRadius = 4
            let width = min(280, max(24, attributed.size().width + 14))
            label.frame = CGRect(x: min(max(8, first.x), max(8, bounds.width - width - 8)),
                                 y: min(max(8, bounds.height - first.y + 6), max(8, bounds.height - 24)), width: width, height: 21)
            label.opacity = manualProgress ? 0 : 1
            group.addSublayer(label)
            textLayer = label
        }
        return DrawingStrokeProgress(strokes: strokes, label: textLayer, trace: trace)
    }

    /// A left-to-right reveal shares its exact local baseline with the cursor.
    /// This is screen ink, never keyboard input into the app underneath.
    private func addText(_ drawing: ScreenDrawing, manualProgress: Bool) -> DrawingStrokeProgress? {
        guard let first = drawing.points.first, !drawing.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let layer, bounds.width > 32, bounds.height > 32 else { return nil }
        let font = NSFont.systemFont(ofSize: 14, weight: .medium)
        let attributed = NSAttributedString(string: drawing.text, attributes: [
            .font: font, .foregroundColor: NSColor(white: 0.97, alpha: 1)])
        let width = min(bounds.width - 24, min(560, max(24, attributed.size().width + 16)))
        let x = min(max(12, first.x), bounds.width - width - 12)
        let y = min(max(12, first.y), bounds.height - 38)
        let group = CALayer(); group.frame = bounds
        let label = CATextLayer()
        label.string = attributed; label.contentsScale = window?.backingScaleFactor ?? 2
        label.truncationMode = .end; label.alignmentMode = .center
        label.backgroundColor = NSColor(white: 0.07, alpha: 0.86).cgColor
        label.cornerRadius = 6
        label.frame = CGRect(x: x, y: bounds.height - y - 25, width: width, height: 25)
        let mask = CALayer(); mask.backgroundColor = NSColor.black.cgColor
        mask.frame = CGRect(x: 0, y: 0, width: manualProgress ? 0 : width, height: 25)
        label.mask = mask; group.addSublayer(label); layer.addSublayer(group)
        groups.append(group)
        if groups.count > 32 { groups.removeFirst().removeFromSuperlayer() }
        return DrawingStrokeProgress(strokes: [], label: label,
            trace: [CGPoint(x: x, y: y + 12.5), CGPoint(x: x + width, y: y + 12.5)], textMask: mask, textWidth: width)
    }
}
