import AppKit
import ApplicationServices
import AVFoundation
import Combine
import UniformTypeIdentifiers
import ImageIO
import QuartzCore

enum DesktopError: LocalizedError {
    case screenPermission, accessibilityPermission, captureFailed, sessionLocked, displayAsleep, invalidCoordinates, invalidAction(String), stopped, appNotFound
    var errorDescription: String? {
        switch self {
        case .screenPermission: return "Разрешите запись экрана для Doppiko в настройках macOS. После изменения разрешения может потребоваться перезапуск приложения."
        case .accessibilityPermission: return "Разрешите Doppiko управление компьютером в разделе «Универсальный доступ»."
        case .captureFailed: return "Не удалось получить изображение экрана."
        case .sessionLocked: return "Mac заблокирован. Разблокируйте его, чтобы Doppiko видел рабочий стол и выполнял действия. Разрешения менять не нужно."
        case .displayAsleep: return "Экран Mac спит. Разбудите его и повторите запрос."
        case .invalidCoordinates: return "Координаты действия выходят за пределы текущего снимка."
        case .invalidAction(let reason): return "Действие отклонено: \(reason)"
        case .stopped: return "Управление остановлено."
        case .appNotFound: return "Приложение не найдено на этом Mac."
        }
    }
}

@MainActor
enum DesktopPermissions {
    static var screenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String:Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
    static var screenGranted: Bool { CGPreflightScreenCaptureAccess() }
    static var accessibilityGranted: Bool { AXIsProcessTrusted() }
    static var microphoneGranted: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    static var microphoneStatus: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "Разрешён"
        case .notDetermined: return "Нужно разрешение"
        case .denied, .restricted: return "Нет доступа"
        @unknown default: return "Неизвестно"
        }
    }
    @discardableResult static func requestScreen() -> Bool { CGRequestScreenCaptureAccess() }
    @discardableResult static func requestAccessibility() -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    static func openSettings(kind: String) {
        let pane: String
        switch kind.lowercased() {
        case "microphone", "mic": pane = "Privacy_Microphone"
        case "screen", "screenrecording": pane = "Privacy_ScreenCapture"
        case "speech": pane = "Privacy_SpeechRecognition"
        default: pane = "Privacy_Accessibility"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) { NSWorkspace.shared.open(url) }
    }
}

/// A bounded native desktop driver. It accepts structured actions only: no
/// generated AppleScript, shell commands, or arbitrary code execution.
@MainActor
final class DesktopController: ObservableObject {
    @Published private(set) var isPointing = false
    @Published private(set) var pointerTrail: [PointerSample] = []
    @Published private(set) var lastAction = ""
    var failSafeEnabled = true
    var reducedMotion = false { didSet { aiPointer.setReducedMotion(reducedMotion) } }
    private(set) var cursorPreferences = AICursorPreferences()
    private var cursorLanguage: AppLanguage = .english
    private var speechCaptionVisible = false
    private var nativeActionCaptionVisible = false
    private var pointResultTimer: Timer?
    private var pointResultLease = AICursorPointResultLease()
    private var stopped = false
    private var pointerModifiers: CGEventFlags = []
    private var heldMovement = HeldPointerMovement()
    private var pointingStart: TimeInterval = 0
    private var globalTrail: [(point: CGPoint, time: TimeInterval)] = []
    private var gestureSession = PointerGestureSession()
    var onPointed: ((PointingObservation) -> Void)?
    private var pointerMonitors: [Any] = []
    private var pointWindowObserver: NSObjectProtocol?
    private var conversationDwell: Timer?
    private var lastPhysicalSample: TimeInterval = 0
    private var frozenPointer: CGPoint?
    /// Input target is distinct from the idle companion's offset position.
    private var lastInputPoint: CGPoint?
    private var pointerTimer: Timer?
    private var heldButton: CGMouseButton?
    func setThinking(_ value: Bool) { aiPointer.thinking = value }
    private let aiPointer = DesktopAIPointer()
    private let cua = CuaDriver()
    private let cuaDesktop: [String: Any] = ["target": ["kind": "desktop", "display_id": "primary"],
                                             "delivery_mode": "foreground"]
    private var guide: GuideSession?
    func muteGuide() { guide?.mute() }
    private let gestureFeedback = DesktopGestureFeedback()
    private var pointerPresentationDepth = 0
    private var canvasCursorVisible = false
    private let pointerProvider: () -> CGPoint
    private let textObservationProvider: () -> DesktopTextObservation?
    var willEditText: ((DesktopTextObservation, String?) throws -> UUID?)?
    var didEditText: ((UUID, DesktopTextObservation?) -> Void)?
    private var keyboardTargetValidator: (() throws -> Void)?
    private var keyboardBatchID: UUID?
    private var batchKeyboardTargetPID: pid_t?

    init(pointerProvider: (() -> CGPoint)? = nil,
         textObservationProvider: (() -> DesktopTextObservation?)? = nil) {
        self.pointerProvider = pointerProvider ?? { CGEvent(source: nil)?.location ?? .zero }
        self.textObservationProvider = textObservationProvider ?? { DesktopTextObserver.focused() }
    }

    func configureCursor(preferences: AICursorPreferences, language: AppLanguage = .english) {
        if cursorPreferences.controlMode != preferences.controlMode { stop(restoreDesktop: false) }
        cursorPreferences = preferences
        cursorLanguage = language
        aiPointer.configure(preferences: preferences, language: language)
    }

    /// Ordinary GUI sessions opt in; standalone diagnostics stay invisible
    /// until they explicitly present an action cursor.
    func setCompanionEnabled(_ enabled: Bool) {
        aiPointer.setCompanionEnabled(enabled, reducedMotion: reducedMotion)
    }

    /// Native file operations have no truthful on-screen icon coordinate.
    /// Show their real progress at the companion's current position instead.
    func showNativeActionCaption(_ text: String) {
        guard !isPointing, !AICursorCaptionPolicy.text(text).isEmpty else { return }
        if !nativeActionCaptionVisible {
            nativeActionCaptionVisible = true
            beginPointerPresentation()
        }
        aiPointer.showCaption(text: text, kind: .action)
    }

    func clearNativeActionCaption() {
        guard nativeActionCaptionVisible else { return }
        nativeActionCaptionVisible = false
        aiPointer.clearCaption()
        endPointerPresentation()
    }

    func showSpeechCaption(_ text: String) {
        guard !isPointing, !AICursorCaptionPolicy.text(text).isEmpty else { return }
        if pointerPresentationDepth == 0 && !speechCaptionVisible {
            aiPointer.begin(at: aiPointer.position ?? frozenPointer ?? currentPointer(), reducedMotion: reducedMotion)
        }
        speechCaptionVisible = true
        aiPointer.setSpeaking(true)
        aiPointer.showCaption(text: text, kind: .speech)
    }

    func clearSpeechCaption() {
        let wasSpeaking = speechCaptionVisible
        speechCaptionVisible = false
        // Routine cancelVoice/finish calls must not erase a just-pointed result.
        guard wasSpeaking else { return }
        aiPointer.setSpeaking(false)
        aiPointer.clearCaption()
        if pointerPresentationDepth == 0, !pointResultLease.isActive(at: ProcessInfo.processInfo.systemUptime) {
            aiPointer.end(immediate: reducedMotion)
        }
    }

    /// Canvas ink and its nib render together inside the owned document view.
    /// Hide the desktop companion for that short lease; never overlay another
    /// application's window or inject mouse input while drawing document ink.
    func presentCanvasCursor(_ sample: CanvasDrawingCursorSample?) {
        let active = sample != nil && cursorPreferences.showsAssistantPointer
            && !stopped && !isPointing && !DesktopPermissions.screenLocked
        canvasCursorVisible = active
        aiPointer.setCanvasDrawing(active)
    }

    private func t(_ en: String, _ ru: String) -> String { cursorLanguage.text(en, ru) }

    func focusedText() -> DesktopTextObservation? { textObservationProvider() }

    /// Restore only the already-validated focused field. Revalidate after
    /// every suspension and before each Unicode chunk, not just once per batch.
    func restoreText(_ text: String, target: DesktopTextObservation, snapshot: DesktopSnapshot) async throws {
        let previous = keyboardTargetValidator
        keyboardTargetValidator = { [weak self] in
            guard let self, TextRestoreGuard.sameField(target, self.focusedText()) else {
                throw DesktopError.invalidAction("Фокус сменился во время восстановления. Ввод остановлен; исходный текст сохранён в истории.")
            }
        }
        defer { keyboardTargetValidator = previous }
        try validateKeyboardTarget()
        guard let current = focusedText(), current.value.utf8.elementsEqual(target.value.utf8) else {
            throw DesktopError.invalidAction("Поле изменилось перед восстановлением. Сначала проверьте новое содержимое.")
        }
        _ = try await perform(["action":"key", "keys":["CMD","A"]], snapshot:snapshot)
        try validateKeyboardTarget()
        guard focusedText()?.value.utf8.elementsEqual(target.value.utf8) == true else {
            throw DesktopError.invalidAction("Содержимое изменилось после выделения. Восстановление остановлено.")
        }
        _ = try await perform(["action":"key", "keys":["BACKSPACE"]], snapshot:snapshot)
        try validateKeyboardTarget()
        guard focusedText()?.value.isEmpty == true else {
            throw DesktopError.invalidAction("Поле не очистилось. Восстановление остановлено до ввода текста.")
        }
        if !text.isEmpty { _ = try await perform(["action":"type", "text":text], snapshot:snapshot) }
    }

    /// Observe only operations that can change text. Pointer travel, selection,
    /// copying and ordinary navigation must not create history checkpoints.
    static func mayEditText(_ action: [String: Any]) -> Bool {
        let kind = ((action["type"] ?? action["action"]) as? String ?? "").lowercased()
        if ["type", "typing", "type_text"].contains(kind) { return true }
        guard ["key", "keypress"].contains(kind) else { return false }
        let keys = ((action["keys"] as? [String]) ?? (action["key"] as? String).map { [$0] } ?? [])
            .map { $0.uppercased() }
        let modifiers: Set<String> = ["CMD", "COMMAND", "META", "CTRL", "CONTROL", "ALT", "OPTION", "SHIFT"]
        let base = keys.filter { !modifiers.contains($0) }
        if base.contains(where: { ["BACKSPACE", "DELETE", "FORWARDDELETE", "FORWARD_DELETE", "RETURN", "ENTER", "SPACE"].contains($0) }) { return true }
        if keys.contains(where: { ["CMD", "COMMAND", "META"].contains($0) }) {
            return base.contains(where: { ["V", "X", "Z"].contains($0) })
        }
        if keys.contains(where: { ["CTRL", "CONTROL"].contains($0) }) {
            return base.contains(where: { ["H", "D", "K", "Y"].contains($0) })
        }
        return base.contains(where: { $0.count == 1 })
    }
    var hasLiveGesture: Bool { gestureFeedback.isVisible }
    var hasAICursor: Bool { aiPointer.isVisible }
    var isSystemCursorRestored: Bool { aiPointer.hardwareCursorRestored }
    private var overlay: DrawingPanel?
    private var fadingOverlay: DrawingPanel?
    private var finishDrawingTimer: Timer?
    private var finishDrawingGeneration = UUID()
    private(set) var completedCursorTraceCount = 0
    private let desktopReveal = DesktopRevealLease()
    var hasRevealedDesktop: Bool { desktopReveal.isActive }
    var hasActiveDrawings: Bool { overlay?.isVisible == true || fadingOverlay?.isVisible == true }

    func beginTask() {
        guide?.cancel(); guide = nil
        cancelPointResult()
        if pointerPresentationDepth == 0, !speechCaptionVisible { aiPointer.end() }
        clearDrawings()
        stopped = false
        completedCursorTraceCount = 0
        lastInputPoint = nil
        keyboardBatchID = nil
        batchKeyboardTargetPID = nil
        DesktopInputOrigin.beginTask()
    }

    func revealDesktop() async throws -> DesktopRevealResult {
        try checkStopped()
        guard DesktopPermissions.screenGranted else { throw DesktopError.screenPermission }
        desktopReveal.reveal()
        do { try await pause(0.18) }
        catch { desktopReveal.restore(); throw error }
        return desktopReveal.result()
    }

    func restoreDesktop() { desktopReveal.restore() }

    private func rememberPoint(_ region: PointerGestureRegion?) {
        guard let region, let onPointed else { return }
        let point = CGPoint(x: region.bounds.midX, y: region.bounds.midY)
        if let item = PointingObservation.capture(region, display: display(at: point).0) { onPointed(item) }
    }

    /// Outside the speaking hold only physical mouse events can start a selection.
    /// A parked pointer, Doppiko's own animation and generated input do not create observations.
    func observeConversationPointer() {
        guard onPointed != nil, pointerMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .leftMouseDown, .scrollWheel]
        let receive: (NSEvent) -> Void = { [weak self] event in
            guard !DesktopInputOrigin.isOwnEvent(event), let cg = event.cgEvent else { return }
            let point = cg.location, type = event.type, stamp = event.timestamp
            MainActor.assumeIsolated { self?.physicalPoint(point, type: type, time: stamp) }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: receive) { pointerMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            // Moving through the chat or its controls is not pointing at desktop content.
            if self?.isPointing == true { receive(event) }
            return event
        }) { pointerMonitors.append(local) }
        pointWindowObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.newPointerScene() } }
    }
    private func newPointerScene() {
        conversationDwell?.invalidate()
        gestureSession.beginScene()
        heldMovement = HeldPointerMovement()
        globalTrail.removeAll(keepingCapacity: true)
    }
    private func physicalPoint(_ point: CGPoint, type: NSEvent.EventType, time: TimeInterval) {
        guard onPointed != nil, !DesktopPermissions.screenLocked else { return }
        if type == .scrollWheel { newPointerScene(); return }
        let sample = PointerSample(x: point.x, y: point.y, elapsed: max(0, time - pointingStart))
        if type == .leftMouseDown {
            rememberPoint(gestureSession.observeRest(sample, click: true))
            return
        }
        guard !isPointing, time - lastPhysicalSample >= 0.04 else { return }
        lastPhysicalSample = time
        rememberPoint(gestureSession.observeRest(sample))
        rememberPoint(gestureSession.append(sample))
        conversationDwell?.invalidate()
        conversationDwell = Timer.scheduledTimer(withTimeInterval: 0.52, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isPointing, self.onPointed != nil, !DesktopPermissions.screenLocked,
                      hypot(self.currentPointer().x - point.x, self.currentPointer().y - point.y) <= 8 else { return }
                self.rememberPoint(self.gestureSession.observeRest(PointerSample(x: point.x, y: point.y,
                    elapsed: max(0, ProcessInfo.processInfo.systemUptime - self.pointingStart))))
            }
        }
        if let conversationDwell { RunLoop.main.add(conversationDwell, forMode: .common) }
    }
    func stopObservingConversationPointer() {
        conversationDwell?.invalidate(); conversationDwell = nil
        pointerMonitors.forEach(NSEvent.removeMonitor)
        pointerMonitors.removeAll()
        if let pointWindowObserver { NSWorkspace.shared.notificationCenter.removeObserver(pointWindowObserver) }
        pointWindowObserver = nil
        gestureSession.reset()
        onPointed = nil
    }

    func beginPointing() {
        beginTask()
        pointerTimer?.invalidate()
        pointingStart = ProcessInfo.processInfo.systemUptime
        globalTrail = []
        gestureSession.reset()
        pointerTrail = []
        frozenPointer = nil
        heldMovement = HeldPointerMovement()
        isPointing = true
        aiPointer.setUserPointing(true)
        gestureFeedback.begin(reducedMotion: reducedMotion)
        samplePointer(force: true)
        pointerTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.samplePointer() }
        }
        if let pointerTimer { RunLoop.main.add(pointerTimer, forMode: .common) }
    }

    func endPointing() {
        if isPointing {
            samplePointer(force: true)
            rememberPoint(gestureSession.finishOpenPoint())
        }
        frozenPointer = currentPointer()
        pointerTimer?.invalidate()
        pointerTimer = nil
        isPointing = false
        aiPointer.setUserPointing(false)
        gestureFeedback.finish()
    }

    func stop(restoreDesktop: Bool = true) {
        stopObservingConversationPointer()
        guide?.cancel(); guide = nil
        cancelPointResult()
        stopped = true
        cua.stop()
        keyboardBatchID = nil
        batchKeyboardTargetPID = nil
        pointerTimer?.invalidate()
        pointerTimer = nil
        isPointing = false
        gestureFeedback.end()
        pointerPresentationDepth = 0
        canvasCursorVisible = false
        aiPointer.setCanvasDrawing(false)
        speechCaptionVisible = false
        nativeActionCaptionVisible = false
        aiPointer.setUserPointing(false)
        aiPointer.end()
        if let button = heldButton {
            postMouse(type: button == .right ? .rightMouseUp : button == .center ? .otherMouseUp : .leftMouseUp,
                      point: currentPointer(), button: button)
            heldButton = nil
        }
        clearDrawings()
        if restoreDesktop { desktopReveal.restore() }
    }

    func capture(includePointing: Bool = true, on selectedDisplay: CGDirectDisplayID? = nil) throws -> DesktopSnapshot {
        guard DesktopPermissions.screenGranted else { throw DesktopError.screenPermission }
        guard !DesktopPermissions.screenLocked else { throw DesktopError.sessionLocked }
        let cursorGlobal = includePointing ? (frozenPointer ?? currentPointer()) : currentPointer()
        let displayID = selectedDisplay ?? display(at: cursorGlobal).0
        guard CGDisplayIsActive(displayID) != 0 else { throw DesktopError.displayAsleep }
        let displayBounds = CGDisplayBounds(displayID)
        guard CGDisplayIsAsleep(displayID) == 0 else { throw DesktopError.displayAsleep }
        // Exclude local feedback from the composited image without ordering it out on the user's display.
        let excluded = GuideWindow.excludedPanels()
        let windows = try GuideWindow.list(excluding: excluded)
        let original = excluded.isEmpty ? CGDisplayCreateImage(displayID) :
            GuideWindow.image(in: displayBounds, windows: windows, bestResolution: true)
        guard let original else { throw DesktopError.captureFailed }
        let factor = min(1, 1280 / Double(max(original.width, original.height)))
        let width = max(1, Int((Double(original.width) * factor).rounded()))
        let height = max(1, Int((Double(original.height) * factor).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw DesktopError.captureFailed }
        context.interpolationQuality = .high
        context.draw(original, in: CGRect(x: 0, y: 0, width: width, height: height))
        func imagePoint(_ global: CGPoint) -> CGPoint {
            CGPoint(x: (global.x - displayBounds.minX) / displayBounds.width * Double(width),
                    y: (global.y - displayBounds.minY) / displayBounds.height * Double(height))
        }
        let cursor = imagePoint(cursorGlobal)
        let relevant = includePointing ? globalTrail.filter { displayBounds.contains($0.point) } : []
        let denseTrail = relevant.map { sample -> PointerSample in
            let point = imagePoint(sample.point)
            return PointerSample(x: point.x, y: point.y, elapsed: max(0, sample.time - pointingStart))
        }
        let selection = PointerGestureSelection(samples: denseTrail)
        // Preserve the selected loop independently of the approach, later
        // movement, and the stationary sample forced at key release.
        let detailSamples = downsample(selection.selectedSamples, maximum: 24)
        let trail = (downsample(selection.contextSamples, maximum: 8) + detailSamples).sorted { $0.elapsed < $1.elapsed }
        let hasPointing = includePointing && (!trail.isEmpty || frozenPointer != nil || isPointing)
        guard let image = context.makeImage() else { throw DesktopError.captureFailed }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { throw DesktopError.captureFailed }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.68] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw DesktopError.captureFailed }
        pointerTrail = trail
        var snapshot = DesktopSnapshot(jpegData: bytes as Data, width: width, height: height, displayBounds: displayBounds,
                                       displayID: displayID, cursor: cursor, trail: trail, capturedAt: Date())
        snapshot.holdPath = PointerGestureSession.compact(denseTrail, maximum:96)
        snapshot.guideWindows = windows
        let globalRegions = includePointing ? gestureSession.visibleRegions.filter { $0.bounds.intersects(displayBounds) } : []
        let mappedRegions = globalRegions.map { region -> PointerGestureRegion in
            let visible = region.bounds.intersection(displayBounds)
            let origin = imagePoint(visible.origin)
            let end = imagePoint(CGPoint(x: visible.maxX, y: visible.maxY))
            return .init(bounds: CGRect(x: origin.x, y: origin.y, width: end.x - origin.x, height: end.y - origin.y),
                samples: region.samples.filter { displayBounds.contains(CGPoint(x: $0.x, y: $0.y)) }.map { sample in
                    let point = imagePoint(CGPoint(x: sample.x, y: sample.y))
                    return PointerSample(x: point.x, y: point.y, elapsed: sample.elapsed)
                }, startedAt: region.startedAt, endedAt: region.endedAt, kind: region.kind)
        }
        snapshot.gestureRegions = mappedRegions.isEmpty ? selection.regions : mappedRegions
        snapshot.gestureLoopBounds = snapshot.gestureRegions.last(where: { $0.kind == .loop })?.bounds ?? selection.loopBounds
        snapshot.gestureDetailSamples = snapshot.gestureRegions.last?.samples ?? detailSamples
        if hasPointing {
            if globalRegions.count > 1 {
                // Two high-resolution crops bound upload cost; the full image
                // and prompt retain every indicated object's bounds.
                for (index, region) in globalRegions.prefix(2).enumerated() {
                    if let focus = makeFocusImage(original: original, displayBounds: displayBounds,
                        fullWidth: width, fullHeight: height, targetRegion: region.bounds, cursor: cursorGlobal) {
                        snapshot.focusImages.append(.init(data: focus.data, region: focus.region, objectIndices: [index + 1]))
                    }
                }
            } else {
                let targetRegion = globalRegions.first?.bounds ?? snapshot.gestureLoopBounds.map { box in
                    CGRect(x: displayBounds.minX + box.minX / Double(width) * displayBounds.width,
                           y: displayBounds.minY + box.minY / Double(height) * displayBounds.height,
                           width: box.width / Double(width) * displayBounds.width,
                           height: box.height / Double(height) * displayBounds.height)
                }
                if let focus = makeFocusImage(original: original, displayBounds: displayBounds,
                    fullWidth: width, fullHeight: height, targetRegion: targetRegion, cursor: cursorGlobal) {
                    snapshot.focusImages = [.init(data: focus.data, region: focus.region,
                        objectIndices: snapshot.gestureRegions.isEmpty ? [] : [1])]
                }
            }
            if let first = snapshot.focusImages.first {
                snapshot.focusJPEGData = first.data
                snapshot.focusRegion = first.region
            }
        }
        return snapshot
    }

    func presentGuide(_ plan: GuidePlan, snapshot: DesktopSnapshot, render: GuideSession.Render?, speechHistory: SpokenHistory = .init(),
                      didSpeak: @escaping @MainActor (String) -> Void = { _ in },
                      validate: @escaping @MainActor () throws -> Void,
                      waitForPreviousSpeech: @MainActor () async throws -> Void = {},
                      speaking: @escaping @MainActor (Bool) -> Void, audioFailure: @MainActor (Error) -> Void,
                      mayUncover: @escaping @MainActor (GuideWindow) -> Bool = { _ in true },
                      didInspect: (@MainActor (Int, GuideVisibility) -> Void)? = nil) async throws {
        let scenes = try plan.stops.map { try GuideScene(stop: $0, image: plan.image, snapshot: snapshot) }
        try checkStopped()
        guide?.cancel()
        let session = GuideSession()
        guide = session
        beginPointerPresentation()
        aiPointer.setSystemCursorCovered(false)
        aiPointer.clearCaption()
        defer {
            if guide === session { guide = nil; endPointerPresentation() }
        }
        var lastSafetyCheck: TimeInterval = 0
        try await session.run(plan: plan, language: cursorLanguage, reducedMotion: reducedMotion, render: render, speechHistory: speechHistory, didSpeak: didSpeak,
            inspect: { i in
                let result = try await scenes[i].inspect(excluding: GuideWindow.excludedPanels())
                didInspect?(i, result)
                return result
            },
            validate: {
                try validate()
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastSafetyCheck >= 0.08 {
                    try self.checkStopped()
                    lastSafetyCheck = now
                }
                guard self.guide === session else { throw CancellationError() }
            }, waitForPreviousSpeech: waitForPreviousSpeech, approach: { try await self.movePointer(to: $0, systemInput: false) },
            drive: { self.aiPointer.drive(to: $0) }, land: { point in
                self.aiPointer.drive(to: point)
                self.aiPointer.indicate()
                guard let tip = self.aiPointer.presentedTip, self.aiPointer.isVisible, hypot(tip.x - point.x, tip.y - point.y) <= 2 else {
                    throw DesktopError.invalidAction("The cursor could not be verified at the visible subject.")
                }
            }, speaking: { active in
                self.aiPointer.setSpeaking(active)
                speaking(active)
            }, audioFailure: audioFailure, mayUncover: mayUncover)
        try validate()
        retainPointResult()
    }

    func perform(_ action: [String: Any], snapshot: DesktopSnapshot, gameInput: Bool = false, prepareNextPoint: (@MainActor (String) -> Void)? = nil, explainPoint: (@MainActor (String) async throws -> Void)? = nil) async throws -> String {
        try checkStopped()
        // A cancellation between mouse-down and mouse-up must never leave a
        // synthetic button held in another application.
        defer {
            if let button = heldButton {
                postMouse(type: button == .right ? .rightMouseUp : button == .center ? .otherMouseUp : .leftMouseUp,
                          point: currentPointer(), button: button)
                heldButton = nil
            }
        }
        let kind = ((action["type"] ?? action["action"]) as? String ?? "").lowercased()
        if kind == "copy_screenshot" {
            guard DesktopPermissions.screenGranted else { throw DesktopError.screenPermission }
            return try snapshot.copyImageRegion(action, to: .general)
        }
        let indicatedPoint: CGPoint?
        if kind == "point" {
            guard let x = number(action["x"]), let y = number(action["y"]) else { throw DesktopError.invalidCoordinates }
            indicatedPoint = try snapshot.annotationPoint(x: x, y: y)
        } else { indicatedPoint = nil }
        let clickMethod = try NativeApplicationInputPolicy.clickMethod(action["click_method"], action: kind)
        let previousModifiers = pointerModifiers
        if ["click", "double_click", "doubleclick", "move", "scroll", "drag"].contains(kind) {
            pointerModifiers = PointerModifiers.flags(try PointerModifiers.parse(action["keys"]))
            if clickMethod == .application, !pointerModifiers.isEmpty {
                pointerModifiers = previousModifiers
                throw DesktopError.invalidAction("Modified clicks require click_method=auto.")
            }
        }
        defer { pointerModifiers = previousModifiers }

        let presentationKinds: Set<String> = ["click", "double_click", "doubleclick", "move", "scroll", "key", "keypress", "type", "typing", "type_text", "drag", "draw", "point", "open_app"]
        let batchNeedsPointer = kind == "batch" && (action["actions"] as? [[String:Any]] ?? []).contains {
            presentationKinds.contains((($0["type"] ?? $0["action"]) as? String ?? "").lowercased())
        }
        let presentsPointer = !isPointing && (presentationKinds.contains(kind) || batchNeedsPointer)
        if presentsPointer { beginPointerPresentation() }
        defer { if presentsPointer { endPointerPresentation() } }
        if kind == "batch" {
            let actions = try Self.batchActions(action)
            let batchID = UUID()
            keyboardBatchID = batchID
            batchKeyboardTargetPID = nil
            defer {
                if keyboardBatchID == batchID {
                    keyboardBatchID = nil
                    batchKeyboardTargetPID = nil
                }
            }
            var results: [String] = []
            for (index, subaction) in actions.enumerated() {
                try checkStopped()
                do {
                    var explanation = explainPoint
                    if let explainPoint, let prepareNextPoint, index + 1 < actions.count {
                        let next = actions[index + 1]
                        if (next["type"] ?? next["action"]) as? String == "point", let phrase = next["say"] as? String,
                           let x = number(next["x"]), let y = number(next["y"]),
                           (try? snapshot.annotationPoint(x: x, y: y)) != nil {
                            explanation = { current in
                                if current != phrase { prepareNextPoint(phrase) }
                                try await explainPoint(current)
                            }
                        }
                    }
                    results.append(try await perform(subaction, snapshot: snapshot, gameInput: gameInput, prepareNextPoint: prepareNextPoint, explainPoint: explanation))
                }
                catch let error as DesktopError {
                    switch error {
                    case .invalidCoordinates, .invalidAction, .appNotFound:
                        throw DesktopError.invalidAction("Batch stopped at step \(index + 1); the first \(index) actions already executed. The current step may also have partially changed the UI. Inspect a fresh screen before continuing and do not repeat completed actions. " + error.localizedDescription)
                    default: throw error
                    }
                }
            }
            try await pause(0.12)
            return "Completed \(actions.count) sequential desktop actions. " + results.enumerated().map { "Step \($0.offset + 1): \($0.element)" }.joined(separator: " ")
        }
        let caption: String
        switch kind {
        case "click", "double_click", "doubleclick": caption = t("Clicking", "Нажимаю")
        case "move": caption = t("Over here", "Вот здесь")
        case "scroll": caption = t("Scrolling", "Листаю")
        case "key", "keypress", "type", "typing", "type_text": caption = t("Typing", "Печатаю")
        case "draw": caption = t("Let me show you", "Сейчас покажу")
        case "drag": caption = t("Moving", "Перемещаю")
        case "open_app": caption = t("Opening", "Открываю")
        default: caption = ""
        }
        if !caption.isEmpty { aiPointer.showCaption(text: caption, kind: .action) }
        if kind == "clear" { clearDrawings(); return "Screen drawings cleared." }
        if kind == "draw" {
            try await draw(action, snapshot: snapshot)
            guard hasActiveDrawings else { throw DesktopError.invalidAction("Annotation window is not visible. Inspect the display and retry.") }
            lastAction = "Подсказка на экране"
            aiPointer.indicate()
            retainPointResult(duration: 12)
            return "A temporary screen annotation is visible."
        }
        if let point = indicatedPoint {
            if let value = action["text"], !(value is String) { throw DesktopError.invalidAction("point text must be a short string") }
            let supplied = AICursorCaptionPolicy.text(action["text"] as? String ?? "")
            if let phrase = action["say"] as? String { prepareNextPoint?(phrase) }
            aiPointer.clearCaption()
            try await movePointer(to: point, systemInput: false)
            aiPointer.showCaption(text: supplied.isEmpty ? t("Here", "Вот здесь") : supplied, kind: .result)
            aiPointer.indicate()
            guard aiPointer.isVisible, let tip = aiPointer.presentedTip, hypot(tip.x-point.x, tip.y-point.y) <= 2 else {
                throw DesktopError.invalidAction("Cursor did not visibly reach the requested location. Inspect the current display.")
            }
            if let phrase = action["say"] as? String, !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await explainPoint?(phrase)
                try checkStopped()
            } else { try await pause(AICursorPointPolicy.dwellDuration) }
            retainPointResult()
            lastAction = t("Indicated", "Показываю")
            return "Indicated the target with the visual cursor and briefly paused; no physical mouse movement or click was sent."
        }
        if kind == "open_app" {
            batchKeyboardTargetPID = nil
            lastInputPoint = nil
            guard let name = action["name"] as? String, !name.isEmpty, name.count <= 160,
                  !name.contains("/"), !name.contains("\\"), !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw DesktopError.invalidAction("некорректное имя приложения") }
            try checkStopped()
            let result: String
            do { result = try await ApplicationAgent.shared.launch(name, beforeLaunch: { try self.checkStopped() }) }
            catch is CancellationError { throw CancellationError() }
            catch { throw DesktopError.invalidAction(error.localizedDescription) }
            try checkStopped()
            try await pause(0.30)
            lastAction = "Открыто: \(name)"
            return result
        }
        guard DesktopPermissions.accessibilityGranted else { throw DesktopError.accessibilityPermission }
        // This lives inside each leaf call, after any earlier click/selection
        // in a batch, so the value belongs to the field actually being edited.
        let textCheckpoint: UUID?
        if Self.mayEditText(action), let before = focusedText() {
            textCheckpoint = try willEditText?(before, action["text"] as? String)
        } else { textCheckpoint = nil }
        defer {
            // Even a partially interrupted edit retains its pre-edit value.
            // The owner checks the task ID before accepting this observation.
            if let textCheckpoint { didEditText?(textCheckpoint, focusedText()) }
        }
        // Cua 0.54 exposes only the primary desktop. Secondary displays, timed game
        // inputs, curved drags and wheel modifiers retain their specific native adapters.
        let cuaPointer = !gameInput && snapshot.displayID == CGMainDisplayID()
        var actionResult: String?
        switch kind {
        case "click", "double_click", "doubleclick":
            let point = try actionPoint(action, snapshot: snapshot)
            let button = try mouseButton(action["button"] as? String ?? "left")
            let count = kind == "click" ? 1 : 2
            let forceApplication = clickMethod == .application
            let expectedFrontmostPID = forceApplication ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
            try await movePointer(to: point, systemInput: (forceApplication || cuaPointer) ? false : nil)
            lastInputPoint = point
            if forceApplication {
                aiPointer.setPhase(.pressed)
                defer { aiPointer.setPhase(.idle) }
                do {
                    let originalFrontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let result = try await withHiddenFeedback {
                        if forceApplication {
                            guard let expectedFrontmostPID,
                                  NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedFrontmostPID else {
                                throw IndependentInputError.unavailable("The foreground application changed while indicating the target. No application click was sent.")
                            }
                            let intent = NativeApplicationInput.captureIntent(at: point)
                            return try await NativeApplicationInput.click(at: point, button: button, count: count, intent: intent)
                        }
                        return try await IndependentDesktopInput.click(at: point, button: button, count: count)
                    }
                    try checkStopped()
                    try await confirmIndependentActivation(result, originalFrontmostPID: originalFrontmostPID)
                    if keyboardBatchID != nil { batchKeyboardTargetPID = result.processID }
                    actionResult = result.toolResult
                } catch let error as IndependentInputError { throw DesktopError.invalidAction(error.localizedDescription) }
                try await pause(0.05)
            } else if cuaPointer {
                let pixel = try CuaDriver.pixel(point, bounds: snapshot.displayBounds)
                var args = cuaDesktop
                args["x"] = pixel.x
                args["y"] = pixel.y
                args["button"] = button == .right ? "right" : button == .center ? "middle" : "left"
                args["count"] = count
                args["modifier"] = try PointerModifiers.parse(action["keys"]).map { $0.lowercased() }
                try checkStopped()
                aiPointer.setPhase(.pressed)
                defer { aiPointer.setPhase(.idle) }
                try await cua.call(.click, args)
                if keyboardBatchID != nil { batchKeyboardTargetPID = NSWorkspace.shared.frontmostApplication?.processIdentifier }
            } else {
                for index in 1...count {
                    try checkStopped()
                    let down: CGEventType = button == .right ? .rightMouseDown : button == .center ? .otherMouseDown : .leftMouseDown
                    let up: CGEventType = button == .right ? .rightMouseUp : button == .center ? .otherMouseUp : .leftMouseUp
                    heldButton = button
                    aiPointer.setPhase(.pressed)
                    postMouse(type: down, point: point, button: button, count: index)
                    try await pause(gameInput ? 0.16 : 0.04)
                    postMouse(type: up, point: point, button: button, count: index)
                    heldButton = nil
                    aiPointer.setPhase(.idle)
                    if index < count { try await pause(0.07) }
                }
            }
            lastAction = t("Clicked", "Нажатие")
        case "move":
            let point = try actionPoint(action, snapshot: snapshot)
            let useCua = cuaPointer && pointerModifiers.isEmpty
            try await movePointer(to: point, systemInput: useCua ? false : nil)
            if useCua {
                var args = cuaDesktop
                let pixel = try CuaDriver.pixel(point, bounds: snapshot.displayBounds)
                args["x"] = pixel.x
                args["y"] = pixel.y
                try checkStopped()
                try await cua.call(.move, args)
            }
            lastInputPoint = point
            lastAction = t("Pointer moved", "Перемещение курсора")
        case "scroll":
            let scrollPoint: CGPoint
            if action["x"] != nil || action["y"] != nil { scrollPoint = try actionPoint(action, snapshot: snapshot) }
            else { scrollPoint = currentPointer() }
            let useCua = cuaPointer && pointerModifiers.isEmpty && snapshot.displayBounds.contains(scrollPoint)
            // AppKit routes wheel input through the hovered view. Moving the real
            // pointer also establishes the flags for this scroll after a modified wheel.
            try await movePointer(to: scrollPoint)
            lastInputPoint = scrollPoint
            let dx = try integer(action["delta_x"] ?? action["scroll_x"] ?? 0, limit: 1200)
            let dy = try integer(action["delta_y"] ?? action["scroll_y"] ?? 0, limit: 1200)
            guard dx != 0 || dy != 0 else { throw DesktopError.invalidAction("пустая прокрутка") }
            if useCua {
                let pixel = try CuaDriver.pixel(scrollPoint, bounds: snapshot.displayBounds)
                for (value, negative, positive) in [(dx, "left", "right"), (dy, "up", "down")] where value != 0 {
                    try checkStopped()
                    var args = cuaDesktop
                    args["x"] = pixel.x
                    args["y"] = pixel.y
                    args["direction"] = value < 0 ? negative : positive
                    args["amount"] = max(1, Int((Double(abs(value)) / 32).rounded()))
                    try await cua.call(.scroll, args)
                }
            } else {
                guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                          wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0) else {
                    throw DesktopError.invalidAction("Не удалось создать событие прокрутки.")
                }
                event.location = scrollPoint
                event.flags = pointerModifiers
                event.post(tap: .cghidEventTap)
            }
            lastAction = t("Scrolled", "Прокрутка")
        case "key", "keypress":
            try validateKeyboardTarget()
            if let point = lastInputPoint { try await movePointer(to: point, systemInput: false) }
            try validateKeyboardTarget()
            let keys = (action["keys"] as? [String]) ?? (action["key"] as? String).map { [$0] } ?? []
            guard !keys.isEmpty, keys.count <= 5 else { throw DesktopError.invalidAction("Укажите от 1 до 5 клавиш.") }
            let aliases = ["command": "cmd", "meta": "cmd", "super": "cmd", "control": "ctrl", "alt": "option",
                           "return": "enter", "esc": "escape", "kp_enter": "enter", "numpad_enter": "enter"]
            let normalized = keys.map { aliases[$0.lowercased()] ?? $0.lowercased() }
            var args = cuaDesktop
            if normalized.count == 1 { args["key"] = normalized[0] }
            else { args["keys"] = normalized }
            try await cua.connect()
            try checkStopped()
            try validateKeyboardTarget()
            try await cua.call(normalized.count == 1 ? .pressKey : .hotkey, args)
            lastAction = "Клавиши: \(keys.joined(separator: "+"))"
        case "type", "typing", "type_text":
            guard let text = action["text"] as? String, !text.isEmpty, text.count <= 4000 else { throw DesktopError.invalidAction("текст должен содержать от 1 до 4000 символов") }
            if let point = lastInputPoint { try await movePointer(to: point, systemInput: false) }
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() == "com.apple.calculator" {
                // Calculator consumes physical keypad events rather than a
                // bulk Unicode text payload. Validate before the first key.
                let codes = try Self.calculatorKeyCodes(for: text)
                for code in codes {
                    try checkStopped()
                    try validateKeyboardTarget()
                    let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
                    let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
                    down?.flags = .maskNumericPad
                    up?.flags = .maskNumericPad
                    if let down { DesktopInputOrigin.markKeyboardEvent(down) }
                    if let up { DesktopInputOrigin.markKeyboardEvent(up) }
                    down?.post(tap: .cghidEventTap)
                    up?.post(tap: .cghidEventTap)
                    try await pause(0.02)
                }
            } else {
                try validateKeyboardTarget()
                var args = cuaDesktop
                args["text"] = text
                try await cua.connect()
                try checkStopped()
                try validateKeyboardTarget()
                try await cua.call(.typeText, args)
            }
            lastAction = "Ввод текста"
        case "drag":
            let points: [CGPoint]
            if let path = action["path"] as? [[String: Any]], (2...64).contains(path.count) {
                points = try path.map { try actionPoint($0, snapshot: snapshot) }
            } else {
                points = [try actionPoint(action, snapshot: snapshot),
                          try actionPoint(["x": action["to_x"] as Any, "y": action["to_y"] as Any], snapshot: snapshot)]
            }
            if cuaPointer && points.count == 2 {
                let from = try CuaDriver.pixel(points[0], bounds: snapshot.displayBounds)
                let to = try CuaDriver.pixel(points[1], bounds: snapshot.displayBounds)
                var args = cuaDesktop
                args["from_x"] = from.x
                args["from_y"] = from.y
                args["to_x"] = to.x
                args["to_y"] = to.y
                args["modifier"] = try PointerModifiers.parse(action["keys"]).map { $0.lowercased() }
                args["duration_ms"] = 260
                try await movePointer(to: points[0], systemInput: false)
                aiPointer.setPhase(.dragging)
                try await cua.connect()
                try checkStopped()
                heldButton = .left
                let tracker = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.heldButton == .left else { return }
                        self.aiPointer.drive(to: self.currentPointer())
                    }
                }
                RunLoop.main.add(tracker, forMode: .common)
                defer { tracker.invalidate(); aiPointer.setPhase(.idle) }
                try await cua.call(.drag, args)
                heldButton = nil
                aiPointer.drive(to: points[1])
                lastInputPoint = points[1]
                lastAction = "Перетаскивание"
                break
            }
            try await movePointer(to: points[0])
            heldButton = .left
            aiPointer.setPhase(.dragging)
            postMouse(type: .leftMouseDown, point: points[0], button: .left)
            defer {
                if heldButton != nil {
                    postMouse(type: .leftMouseUp, point: currentPointer(), button: .left)
                    heldButton = nil
                }
            }
            try await pause(0.04)
            try await movePointer(along: points, type: .leftMouseDragged, button: .left)
            postMouse(type: .leftMouseUp, point: points.last!, button: .left)
            heldButton = nil
            aiPointer.setPhase(.idle)
            lastAction = "Перетаскивание"
        case "wait":
            try await pause(0.5)
            lastAction = t("Ready", "Готов")
        default: throw DesktopError.invalidAction("неизвестная команда \(kind.prefix(40))")
        }
        // Native events remain ordered. A batch verifies once at its end;
        // avoid a redundant render pause after each key or pointer-only move.
        if keyboardBatchID == nil || !["move", "key", "keypress", "type", "typing", "type_text"].contains(kind) {
            try await pause(0.12)
        }
        return actionResult ?? "Completed desktop action: \(kind). Inspect a fresh screenshot before continuing."
    }

    func clearDrawings() {
        finishDrawingGeneration = UUID()
        finishDrawingTimer?.invalidate()
        finishDrawingTimer = nil
        overlay?.orderOut(nil)
        overlay = nil
        fadingOverlay?.orderOut(nil)
        fadingOverlay = nil
    }

    /// Keep the visual result readable after speech. New work/Stop cancels
    /// this timer, so an old lease cannot restore apps during a new gesture.
    func finishTaskDrawings(linger: TimeInterval = 12) {
        finishDrawingTimer?.invalidate()
        finishDrawingTimer = nil
        finishDrawingGeneration = UUID()
        let generation = finishDrawingGeneration
        let panel = overlay
        guard panel != nil || desktopReveal.isActive else { return }
        let delay = linger.isFinite ? min(30, max(0, linger)) : 12
        if delay == 0 {
            if let panel { fadeTaskDrawings(panel, generation: generation) }
            else { desktopReveal.restore() }
            return
        }
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, self.finishDrawingGeneration == generation else { return }
                self.finishDrawingTimer = nil
                if let panel {
                    guard self.overlay === panel else { return }
                    self.fadeTaskDrawings(panel, generation: generation)
                } else if self.overlay == nil {
                    self.desktopReveal.restore()
                }
            }
        }
        finishDrawingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func fadeTaskDrawings(_ panel: DrawingPanel, generation: UUID) {
        guard overlay === panel, finishDrawingGeneration == generation else { return }
        fadingOverlay?.orderOut(nil)
        fadingOverlay = panel
        overlay = nil
        if reducedMotion {
            panel.orderOut(nil)
            fadingOverlay = nil
            desktopReveal.restore()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, let panel, self.finishDrawingGeneration == generation, self.fadingOverlay === panel else { return }
                panel.orderOut(nil)
                self.fadingOverlay = nil
                self.desktopReveal.restore()
            }
        }
    }

    /// Validate the entire envelope before the first side effect. Each leaf is
    /// still checked by the ordinary native driver when executed.
    static func batchActions(_ action: [String: Any]) throws -> [[String: Any]] {
        guard let actions = action["actions"] as? [[String: Any]], (1...8).contains(actions.count) else {
            throw DesktopError.invalidAction("группа должна содержать от 1 до 8 действий")
        }
        let allowed = Set(["clear", "draw", "open_app", "click", "double_click", "doubleclick", "move", "scroll", "key", "keypress", "type", "typing", "type_text", "drag", "point", "wait"])
        for item in actions {
            let kind = ((item["type"] ?? item["action"]) as? String ?? "").lowercased()
            guard allowed.contains(kind) else { throw DesktopError.invalidAction("вложенные группы и неизвестные действия запрещены") }
        }
        return actions
    }

    /// Layout-independent numeric input. No key is posted until the entire
    /// expression has passed validation, so unsupported text cannot half-type.
    static func calculatorKeyCodes(for text: String) throws -> [CGKeyCode] {
        guard !text.isEmpty, text.count <= 128 else {
            throw DesktopError.invalidAction("в Калькуляторе вводите выражение длиной от 1 до 128 символов")
        }
        let digitCodes: [Character: CGKeyCode] = ["0":82, "1":83, "2":84, "3":85, "4":86, "5":87, "6":88, "7":89, "8":91, "9":92]
        var codes: [CGKeyCode] = []
        for character in text {
            if character.isWhitespace { continue }
            if let digit = digitCodes[character] { codes.append(digit); continue }
            switch character {
            case "+": codes.append(69)
            case "-", "−": codes.append(78)
            case "*", "×": codes.append(67)
            case "/", "÷": codes.append(75)
            case "=": codes.append(81)
            case ".", ",": codes.append(65)
            default:
                throw DesktopError.invalidAction("Калькулятор принимает цифры, десятичный разделитель и + − × ÷ =. Для других команд используйте кнопки приложения.")
            }
        }
        guard !codes.isEmpty else { throw DesktopError.invalidAction("выражение Калькулятора пустое") }
        return codes
    }

    private func checkStopped() throws {
        guard !DesktopPermissions.screenLocked else { throw DesktopError.sessionLocked }
        try Task.checkCancellation()
        guard !stopped, !DesktopInputOrigin.stopRequested else { throw DesktopError.stopped }
        if failSafeEnabled {
            let point = currentPointer()
            let (_, bounds) = display(at: point)
            if point.x <= bounds.minX + 2 && point.y <= bounds.minY + 2 {
                stop()
                throw DesktopError.stopped
            }
        }
    }
    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        try checkStopped()
    }
    private func currentPointer() -> CGPoint { pointerProvider() }
    private func display(at point: CGPoint) -> (CGDirectDisplayID, CGRect) {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        if CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success {
            for id in ids.prefix(Int(count)) { let bounds = CGDisplayBounds(id); if bounds.contains(point) { return (id, bounds) } }
        }
        return (CGMainDisplayID(), CGDisplayBounds(CGMainDisplayID()))
    }
    private func samplePointer(force: Bool = false) {
        let point = currentPointer()
        let time = ProcessInfo.processInfo.systemUptime
        gestureFeedback.update(point: point, at: time)
        let sample = PointerSample(x: point.x, y: point.y, elapsed: max(0, time - pointingStart))
        if heldMovement.movedTo(point) { rememberPoint(gestureSession.observeRest(sample)) }
        if !force, let last = globalTrail.last {
            if hypot(point.x - last.point.x, point.y - last.point.y) < 2 || time - last.time < 1.0 / 65 {
                // Visual samples follow the hand at 60 Hz independently;
                // the gesture record retains meaningful movement between frames.
                return
            }
        }
        globalTrail.append((point, time))
        rememberPoint(gestureSession.append(sample))
        if globalTrail.count >= 4096 { globalTrail = downsample(globalTrail, maximum:2048) }
    }
    private func downsample<T>(_ points: [T], maximum: Int) -> [T] {
        guard points.count > maximum else { return points }
        return (0..<maximum).map { points[Int((Double($0) * Double(points.count - 1) / Double(maximum - 1)).rounded())] }
    }
    private func makeFocusImage(original: CGImage, displayBounds: CGRect, fullWidth: Int, fullHeight: Int,
                                targetRegion: CGRect?, cursor: CGPoint) -> (data: Data, region: CGRect)? {
        guard displayBounds.width > 0, displayBounds.height > 0, original.width > 0, original.height > 0 else { return nil }
        // Use the same completed loop as the prompt, before decimating its
        // samples. A pause after circling must not recenter this crop elsewhere.
        let target = targetRegion ?? CGRect(origin: cursor, size: .zero)
        let cropWidth = min(displayBounds.width, min(600, max(180, target.width + 180)))
        let cropHeight = min(displayBounds.height, min(450, max(140, target.height + 180)))
        let logicalRect = CGRect(
            x: min(max(displayBounds.minX, target.midX - cropWidth / 2), displayBounds.maxX - cropWidth),
            y: min(max(displayBounds.minY, target.midY - cropHeight / 2), displayBounds.maxY - cropHeight),
            width: cropWidth, height: cropHeight)
        let sourceX = CGFloat(original.width) / displayBounds.width
        let sourceY = CGFloat(original.height) / displayBounds.height
        let sourceRect = CGRect(x: (logicalRect.minX - displayBounds.minX) * sourceX,
                                y: (logicalRect.minY - displayBounds.minY) * sourceY,
                                width: logicalRect.width * sourceX, height: logicalRect.height * sourceY)
            .integral.intersection(CGRect(x: 0, y: 0, width: original.width, height: original.height))
        guard !sourceRect.isNull, sourceRect.width > 0, sourceRect.height > 0,
              let crop = original.cropping(to: sourceRect) else { return nil }
        let scale = min(1, 768 / Double(max(crop.width, crop.height)))
        let width = max(1, Int((Double(crop.width) * scale).rounded()))
        let height = max(1, Int((Double(crop.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        // The zoom deliberately contains untouched original pixels, so the
        // cursor trail cannot paint over a small icon inside the loop.
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.80] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let region = CGRect(x: sourceRect.minX / CGFloat(original.width) * CGFloat(fullWidth),
                            y: sourceRect.minY / CGFloat(original.height) * CGFloat(fullHeight),
                            width: sourceRect.width / CGFloat(original.width) * CGFloat(fullWidth),
                            height: sourceRect.height / CGFloat(original.height) * CGFloat(fullHeight))
        return (data as Data, region)
    }
    private func validateKeyboardTarget() throws {
        try keyboardTargetValidator?()
        if keyboardBatchID != nil,
           !IndependentInputPolicy.keyboardTargetIsValid(expectedProcessID: batchKeyboardTargetPID,
                frontmostProcessID: NSWorkspace.shared.frontmostApplication?.processIdentifier) {
            throw DesktopError.invalidAction("The foreground application changed after the accessibility click. No further text/key input was sent. Inspect the current screen; do not repeat the completed click.")
        }
    }

    private func confirmIndependentActivation(_ result: IndependentClickOutcome, originalFrontmostPID: pid_t?) async throws {
        let wait = IndependentActivationWait(outcome: result, originalFrontmostProcessID: originalFrontmostPID,
            ownProcessID: ProcessInfo.processInfo.processIdentifier, startedAt: ProcessInfo.processInfo.systemUptime)
        let initial = wait.observe(frontmostProcessID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                   now: ProcessInfo.processInfo.systemUptime)
        if initial == .ready { return }
        if initial == .foregroundChanged {
            throw DesktopError.invalidAction("The accessibility action completed and foreground switched to another application. Remaining input was stopped so its new screen can be inspected. Do not repeat the completed click or bring its old application back.")
        }
        guard let target = NSRunningApplication(processIdentifier: result.processID), !target.isTerminated else {
            throw DesktopError.invalidAction("The accessibility action may already have completed, but its application exited. No keyboard input followed. Inspect the current screen; do not repeat the click.")
        }
        let requested = target.activate(options: [])
        while true {
            try checkStopped()
            let status = wait.observe(frontmostProcessID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                      now: ProcessInfo.processInfo.systemUptime)
            switch status {
            case .ready: return
            case .foregroundChanged:
                throw DesktopError.invalidAction("The foreground application changed while the accessibility action was completing. Remaining input was stopped. Inspect the new screen; do not repeat the completed click.")
            case .timedOut:
                let reason = requested ? "The target application did not become active in time." : "The target application did not accept activation."
                throw DesktopError.invalidAction(reason + " The accessibility click may already have executed. No keyboard input followed; inspect the current screen and do not repeat that click.")
            case .waiting:
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    /// AX hit testing must see application controls, not feedback windows.
    private func withHiddenFeedback<T>(_ operation: () async throws -> T) async rethrows -> T {
        let drawingVisible = overlay?.isVisible == true
        let fadingVisible = fadingOverlay?.isVisible == true
        aiPointer.suspend(); gestureFeedback.suspend()
        if drawingVisible { overlay?.orderOut(nil) }
        if fadingVisible { fadingOverlay?.orderOut(nil) }
        CATransaction.flush()
        defer {
            aiPointer.resume()
            gestureFeedback.resume()
            if drawingVisible { overlay?.orderFrontRegardless() }
            if fadingVisible { fadingOverlay?.orderFrontRegardless() }
        }
        return try await operation()
    }
    private func cancelPointResult() {
        pointResultTimer?.invalidate()
        pointResultTimer = nil
        pointResultLease.cancel()
    }
    private func retainPointResult(duration: TimeInterval = AICursorPointPolicy.resultDuration) {
        pointResultTimer?.invalidate()
        let token = pointResultLease.retain(at: ProcessInfo.processInfo.systemUptime, duration: duration)
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pointResultLease.expire(token, at: ProcessInfo.processInfo.systemUptime) else { return }
                self.pointResultTimer = nil
                if self.pointerPresentationDepth == 0, !self.speechCaptionVisible {
                    self.aiPointer.end(immediate: self.reducedMotion)
                }
            }
        }
        pointResultTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    private func beginPointerPresentation() {
        cancelPointResult()
        if pointerPresentationDepth == 0 {
            aiPointer.begin(at: aiPointer.isVisible ? (aiPointer.position ?? currentPointer()) : currentPointer(), reducedMotion: reducedMotion)
        }
        pointerPresentationDepth += 1
    }
    private func endPointerPresentation() {
        guard pointerPresentationDepth > 0 else { return }
        pointerPresentationDepth -= 1
        if pointerPresentationDepth == 0, !speechCaptionVisible,
           !pointResultLease.isActive(at: ProcessInfo.processInfo.systemUptime) { aiPointer.end(immediate: reducedMotion) }
    }
    private func movePointer(to point: CGPoint, systemInput: Bool? = nil) async throws {
        let systemInput = systemInput ?? cursorPreferences.usesSystemInput
        let start = systemInput ? currentPointer() : (aiPointer.position ?? frozenPointer ?? currentPointer())
        try await movePointer(along: [start, point], type: .mouseMoved, button: .left, systemInput: systemInput)
    }
    private func movePointer(along points: [CGPoint], type: CGEventType, button: CGMouseButton, systemInput: Bool? = nil) async throws {
        let systemInput = systemInput ?? cursorPreferences.usesSystemInput
        aiPointer.setSystemCursorCovered(systemInput)
        guard let destination = points.last else { return }
        defer { if type == .mouseMoved { aiPointer.setPhase(.idle) } }
        let distance = DesktopMotion.length(of: points)
        let travel = DesktopMotion.duration(distance: distance, reducedMotion: reducedMotion)
        let duration = systemInput ? travel : travel * 2.1
        let frames = duration == 0 ? 1 : max(1, Int(ceil(duration * 60)))
        for frame in 1...frames {
            try checkStopped()
            let progress = Double(frame) / Double(frames)
            let point = frame == frames ? destination : DesktopMotion.point(on: points, progress: DesktopMotion.ease(progress))
            if systemInput { postMouse(type: type, point: point, button: button) }
            aiPointer.drive(to: point)
            if frame < frames { try await pause(duration / Double(frames)) }
        }
    }
    private func actionPoint(_ action: [String: Any], snapshot: DesktopSnapshot) throws -> CGPoint {
        guard let x = number(action["x"]), let y = number(action["y"]) else { throw DesktopError.invalidCoordinates }
        return try snapshot.globalPoint(x: x, y: y)
    }
    private func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue.isFinite ? number.doubleValue : nil
    }
    private func integer(_ value: Any, limit: Int) throws -> Int {
        guard let n = number(value), abs(n) <= Double(limit), n.rounded() == n else { throw DesktopError.invalidAction("неверная величина прокрутки") }
        return Int(n)
    }
    private func mouseButton(_ value: String) throws -> CGMouseButton {
        switch value.lowercased() {
        case "left": return .left
        case "right": return .right
        case "middle", "center": return .center
        default: throw DesktopError.invalidAction("неизвестная кнопка мыши")
        }
    }
    private func postMouse(type: CGEventType, point: CGPoint, button: CGMouseButton, count: Int = 1) {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.flags = pointerModifiers
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        event?.post(tap: .cghidEventTap)
    }


    private func draw(_ action: [String: Any], snapshot: DesktopSnapshot) async throws {
        let shape = (action["shape"] as? String ?? "rect").lowercased()
        guard ["rect", "rectangle", "circle", "arrow", "path", "text"].contains(shape) else { throw DesktopError.invalidAction("неизвестный вид подсказки") }
        var points: [CGPoint] = []
        if let raw = action["points"] as? [[String: Any]], (2...64).contains(raw.count) {
            points = try raw.map {
                guard let x = number($0["x"]), let y = number($0["y"]) else { throw DesktopError.invalidCoordinates }
                _ = try snapshot.annotationPoint(x: x, y: y)
                return CGPoint(x: x, y: y)
            }
        } else {
            guard let x = number(action["x"]), let y = number(action["y"]) else { throw DesktopError.invalidCoordinates }
            _ = try snapshot.annotationPoint(x: x, y: y)
            let width = number(action["width"]) ?? (shape == "text" ? 0 : 60)
            let height = number(action["height"]) ?? (shape == "text" ? 0 : 60)
            guard (shape == "text" || (width > 0 && height > 0)), width >= 0, height >= 0, x + width <= Double(snapshot.width), y + height <= Double(snapshot.height) else { throw DesktopError.invalidCoordinates }
            points = [CGPoint(x: x, y: y), CGPoint(x: x + width, y: y + height)]
        }
        let scaleX = snapshot.displayBounds.width / Double(snapshot.width)
        let scaleY = snapshot.displayBounds.height / Double(snapshot.height)
        points = points.map { CGPoint(x: $0.x * scaleX, y: $0.y * scaleY) }
        let label = String((action["text"] as? String ?? "").prefix(140))
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let frame = CGRect(x: snapshot.displayBounds.minX, y: mainHeight - snapshot.displayBounds.maxY,
                           width: snapshot.displayBounds.width, height: snapshot.displayBounds.height)
        guard shape != "text" || !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopError.invalidAction("надпись не должна быть пустой")
        }
        let drawing = ScreenDrawing(shape: shape, points: points, text: label)
        finishDrawingGeneration = UUID()
        finishDrawingTimer?.invalidate()
        finishDrawingTimer = nil
        if overlay?.frame != frame { clearDrawings() }
        if overlay == nil { overlay = DrawingPanel(frame: frame) }
        guard let stroke = overlay?.drawingView.add(drawing, animated: false, manualProgress: true) else {
            throw DesktopError.invalidAction("не удалось подготовить слой рисунка")
        }
        let globalTrace = stroke.trace.map { CGPoint(x: snapshot.displayBounds.minX + $0.x,
                                                    y: snapshot.displayBounds.minY + $0.y) }
        guard globalTrace.count >= 2 else { throw DesktopError.invalidAction("рисунок должен иметь ненулевой контур") }
        // Visual annotations never move or press the hardware pointer.
        try await movePointer(to: globalTrace[0], systemInput: false)
        overlay?.alphaValue = 1
        overlay?.orderFrontRegardless()
        let duration = 1.65 * DesktopMotion.drawingDuration(distance: DesktopMotion.length(of: globalTrace), reducedMotion: reducedMotion)
        let frames = duration == 0 ? 1 : max(1, Int(ceil(duration * 60)))
        for index in 1...frames {
            try checkStopped()
            let progress = DesktopMotion.ease(Double(index) / Double(frames))
            let point = index == frames ? globalTrace[globalTrace.count-1] : DesktopMotion.point(on: globalTrace, progress: progress)
            aiPointer.drive(to: point)
            stroke.set(progress)
            if index < frames { try await pause(duration / Double(frames)) }
        }
        stroke.set(1)
        aiPointer.setPhase(.idle)
        // Let the final layer commit reach the verification capture.
        try await pause(0.03)
        completedCursorTraceCount += 1
    }
}

