import ApplicationServices
import AppKit
import AVFoundation
import Foundation
import Combine

@MainActor
final class HeadEngine: ObservableObject {
    let preview = CameraPreviewModel()
    private let diagnosticsOnly = ["--snapshot", "--preview-check", "--camera-check"].contains(where: CommandLine.arguments.contains)
    @Published private(set) var isRunning = false
    @Published private(set) var isStarting = false
    @Published private(set) var isPaused = false
    @Published private(set) var calibrated = false
    @Published private(set) var progress = 0.0
    @Published private(set) var status = "Выключено"
    @Published private(set) var faceVisible = false
    @Published private(set) var automationSuspended = false
    @Published private(set) var permissionCamera = false
    @Published private(set) var permissionAccessibility = false
    @Published var sensitivity = UserDefaults.standard.object(forKey: "sensitivity") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(sensitivity, forKey: "sensitivity") }
    }
    @Published var smoothing = UserDefaults.standard.object(forKey: "smoothing") as? Double ?? 0.55 {
        didSet { UserDefaults.standard.set(smoothing, forKey: "smoothing") }
    }
    @Published var deadZone = UserDefaults.standard.object(forKey: "deadZone") as? Double ?? 0.035 {
        didSet { UserDefaults.standard.set(deadZone, forKey: "deadZone") }
    }
    @Published var invertX = UserDefaults.standard.bool(forKey: "invertX") {
        didSet { UserDefaults.standard.set(invertX, forKey: "invertX") }
    }
    @Published var invertY = UserDefaults.standard.bool(forKey: "invertY") {
        didSet { UserDefaults.standard.set(invertY, forKey: "invertY") }
    }
    @Published var dwellEnabled = UserDefaults.standard.bool(forKey: "dwellEnabled") {
        didSet {
            UserDefaults.standard.set(dwellEnabled, forKey: "dwellEnabled")
            dwell.reset()
        }
    }

    private let camera = CameraTracker()
    private let cursor = SystemCursor()
    private var model = HeadMotionModel()
    private var calibration = NeutralCalibration()
    private var dwell = DwellClickController()
    private var lastFrameTime: TimeInterval?
    private var lastFaceTime: TimeInterval?
    private var monitor: Timer?
    private var hotkey: HotkeyManager?
    private var continuity = HeadTrackingContinuity()
    private var lastProgressPublish: TimeInterval = -.infinity
    private var startRequest = UUID()
    private var captureStartedAt: TimeInterval?
    private var workspaceObserver: NSObjectProtocol?
    private var automationObservers = [NSObjectProtocol]()
    private var doppikoAutomationActive = false
    private var doppikoExitObserver: NSObjectProtocol?
    private var permissionFeedback = KomekPermissionFeedback()

    init() {
        // Snapshot mode renders native views without registering shortcuts,
        // requesting permissions, starting timers or opening capture devices.
        if diagnosticsOnly { return }
        camera.onDetection = { [weak self] detection, time in
            self?.consume(detection, capturedAt: time)
        }
        camera.onPreview = { [weak self] frame in
            guard let self, self.isRunning else { return }
            self.preview.update(frame)
        }
        camera.onError = { [weak self] message in
            guard let self, self.isRunning else { return }
            self.stop()
            self.status = message
        }
        // Older versions needed a manual inversion to compensate for camera
        // coordinates. Migrate once; later explicit axis choices are retained.
        let defaults = UserDefaults.standard
        if defaults.integer(forKey: "coordinateMappingVersion") < 1 {
            invertX = false
            invertY = false
            defaults.set(1, forKey: "coordinateMappingVersion")
        }
        refreshPermissions()
        sensitivity = Self.bounded(sensitivity, 0.3...2.5, fallback: 1)
        smoothing = Self.bounded(smoothing, 0...1, fallback: 0.55)
        deadZone = Self.bounded(deadZone, 0.015...0.10, fallback: 0.035)
        let distributed = DistributedNotificationCenter.default()
        for (name, active) in [("app.doppiko.desktop.automation-start", true),
                               ("app.doppiko.desktop.automation-end", false)] {
            automationObservers.append(distributed.addObserver(
                forName: Notification.Name(name), object: "app.doppiko.desktop", queue: .main
            ) { [weak self] notification in
                guard notification.object as? String == "app.doppiko.desktop" else { return }
                Task { @MainActor [weak self] in self?.setDoppikoAutomation(active) }
            })
        }
        // Ask a running host for its current state, including when Komek
        // starts in the middle of an already-running computer-use task.
        distributed.postNotificationName(Notification.Name("ai.komek.headcontrol.ready"),
            object:"ai.komek.headcontrol", userInfo:nil, deliverImmediately:true)
        doppikoExitObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.didTerminateApplicationNotification, object:nil, queue:.main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "app.doppiko.desktop" else { return }
            Task { @MainActor [weak self] in
                // A diagnostic or duplicate instance may exit while the real
                // host still owns the pointer. Resume only after the last host.
                guard !NSRunningApplication.runningApplications(withBundleIdentifier: "app.doppiko.desktop")
                    .contains(where: { !$0.isTerminated }) else { return }
                self?.setDoppikoAutomation(false)
            }
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.stop()
                self.status = "Mac перешёл в сон. Запустите управление снова после пробуждения"
            }
        }
        // The hotkey remains active only while this optional add-on is open.
        hotkey = HotkeyManager { [weak self] in
            Task { @MainActor [weak self] in self?.togglePause() }
        }
        monitor = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkTimeout() }
        }
    }

    deinit {
        monitor?.invalidate()
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver) }
        if let doppikoExitObserver { NSWorkspace.shared.notificationCenter.removeObserver(doppikoExitObserver) }
        automationObservers.forEach(DistributedNotificationCenter.default().removeObserver)
        camera.stop()
    }

    func refreshPermissions() {
        let permissions = KomekPermissionState.current()
        if permissionCamera != permissions.cameraAuthorized { permissionCamera = permissions.cameraAuthorized }
        if permissionAccessibility != permissions.cursorAuthorized { permissionAccessibility = permissions.cursorAuthorized }
        if permissionFeedback.consumeResolved(by: permissions), !isStarting {
            if !isRunning { status = "Доступ настроен. Нажмите «Начать»" }
            else if isPaused { status = "Доступ восстановлен. Нажмите «Продолжить»" }
        }
    }

    private func permissionIssue(_ message: String) {
        permissionFeedback.markIssue()
        status = message
    }

    func restartApplication() {
        stop()
        do { try KomekLifecycle.relaunch() }
        catch { status = "Не удалось перезапустить Komek.AI. Закройте приложение и откройте его снова" }
    }

    func openCameraSettings() {
        refreshPermissions()
        guard !permissionCamera else { return }
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshPermissions() }
            }
            return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    func openAccessibilitySettings() {
        refreshPermissions()
        guard !permissionAccessibility else { return }
        cursor.requestControlAccess()
        refreshPermissions()
        guard !permissionAccessibility else { return }
        permissionIssue("Включите «Универсальный доступ» для текущей копии Komek.AI")
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func start() {
        guard !diagnosticsOnly else { return }
        guard !isStarting else { return }
        guard hotkey?.isRegistered == true else {
            status = "Не удалось зарегистрировать экстренную паузу ⌃⇧K. Закройте другое приложение с этим сочетанием и перезапустите Komek.AI"
            return
        }
        if isRunning {
            if isPaused { resume() }
            return
        }
        refreshPermissions()
        if !permissionAccessibility {
            cursor.requestControlAccess()
            refreshPermissions()
            if !permissionAccessibility {
                permissionIssue("Нет доступа к управлению курсором. Если он уже включён, перезапустите Komek.AI")
                return
            }
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: beginCapture()
        case .notDetermined:
            isStarting = true
            let request = UUID()
            startRequest = request
            status = "Ожидаем разрешения на камеру…"
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self, self.startRequest == request else { return }
                    self.isStarting = false
                    self.permissionCamera = granted
                    if granted { self.beginCapture() }
                    else { self.permissionIssue("Доступ к камере не предоставлен") }
                }
            }
        case .denied, .restricted:
            permissionIssue("Разрешите камеру в Системных настройках macOS")
        @unknown default: status = "Неизвестное состояние камеры"
        }
    }

    private func beginCapture() {
        refreshPermissions()
        guard permissionCamera && permissionAccessibility else {
            permissionIssue("Проверьте разрешения macOS и нажмите «Начать»")
            return
        }
        isStarting = false
        isRunning = true
        isPaused = false
        resetTracking()
        captureStartedAt = ProcessInfo.processInfo.systemUptime
        status = "Ищем лицо…"
        if doppikoAutomationActive {
            automationSuspended = true
            status = "Курсор управляется Doppiko"
        }
        camera.start()
    }

    func stop() {
        startRequest = UUID()
        isStarting = false
        captureStartedAt = nil
        isRunning = false
        isPaused = false
        if automationSuspended { automationSuspended = false }
        status = "Выключено"
        faceVisible = false
        resetTracking()
        camera.stop()
        preview.clear()
    }

    func pause() {
        guard isRunning else { return }
        isPaused = true
        resetTracking()
        status = "Пауза. Для продолжения нажмите ⌃⇧K или «Продолжить»"
    }

    func resume() {
        guard isRunning else { start(); return }
        refreshPermissions()
        guard permissionAccessibility && permissionCamera else {
            permissionIssue("Проверьте разрешения macOS")
            return
        }
        isPaused = false
        resetTracking()
        status = automationSuspended ? "Курсор управляется Doppiko" : "Смотрите прямо в камеру для калибровки"
    }

    func togglePause() {
        if !isRunning { return }
        if isPaused { resume() } else { pause() }
    }

    func recalibrate() {
        guard isRunning else { return }
        resetTracking()
        status = "Смотрите прямо в камеру, не двигаясь"
    }

    private func resetTracking() {
        captureStartedAt = isRunning ? ProcessInfo.processInfo.systemUptime : nil
        model.reset()
        calibration.reset()
        dwell.reset()
        if calibrated { calibrated = false }
        setProgress(0, force: true)
        lastFrameTime = nil
        lastFaceTime = nil
        continuity.reset()
    }

    private func consume(_ detection: CameraTracker.Detection, capturedAt: TimeInterval) {
        guard isRunning else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // A blocked UI must not replay historic head motion when it catches up.
        guard capturedAt.isFinite, now >= capturedAt, now - capturedAt <= 0.35 else {
            setFaceVisible(false)
            resetTracking()
            if !isPaused && !automationSuspended { setStatus("Смотрите прямо в камеру для новой калибровки") }
            return
        }
        if isPaused || automationSuspended {
            // The camera remains explicitly running during pause; show actual
            // detection without calibrating, dwelling or moving the cursor.
            if case .pose(let pose) = detection { setFaceVisible(pose.isValid) }
            else { setFaceVisible(false) }
            return
        }
        switch detection {
        case .noFace, .multipleFaces:
            // Never combine a partial baseline or dwell timer across a missing face.
            calibration.reset()
            setProgress(calibrated ? 1 : 0, force: true)
            dwell.reset()
            lastFrameTime = nil
            setFaceVisible(false)
            if continuity.observe(singleValidFace: false, at: now) == .resetRequired {
                if calibrated { resetTracking() }
                setStatus(detection.isMultiple ? "В кадре несколько лиц — управление остановлено" : "Лицо потеряно — управление остановлено")
            }
        case .pose(let pose):
            guard pose.isValid else {
                setFaceVisible(false)
                resetTracking()
                setStatus("Нестабильные данные лица. Смотрите прямо для новой калибровки")
                return
            }
            if continuity.observe(singleValidFace: true, at: now) == .resetRequired {
                resetTracking()
                _ = continuity.observe(singleValidFace: true, at: now)
            }
            setFaceVisible(true)
            lastFaceTime = now
            if !calibrated {
                if let neutral = calibration.add(pose) {
                    model.calibrate(to: neutral)
                    calibrated = true
                    setProgress(1, force: true)
                    setStatus("Управление головой активно. ⌃⇧K — пауза")
                    lastFrameTime = now
                } else {
                    setProgress(calibration.progress)
                    setStatus("Калибровка: смотрите прямо, не двигайтесь")
                }
                return
            }
            guard cursor.canControlCursor else {
                pause()
                permissionIssue("Доступ к управлению курсором отозван. Проверьте настройки macOS")
                return
            }
            let dt = max(1.0 / 120.0, min(0.12, now - (lastFrameTime ?? now)))
            lastFrameTime = now
            let settings = HeadControlConfiguration(sensitivity: sensitivity, deadZone: deadZone,
                                                     smoothing: smoothing, invertX: invertX, invertY: invertY, maxSpeed: 1000)
            let motion = model.update(pose: pose, at: now, config: settings)
            if let location = cursor.move(motion, elapsed: dt), dwellEnabled {
                if dwell.shouldClick(at: location, time: now) { cursor.leftClick(at: location) }
            }
        }
    }

    private func checkTimeout() {
        refreshPermissions()
        guard isRunning else { return }
        guard permissionCamera && permissionAccessibility else {
            stop()
            permissionIssue("Разрешение на камеру или управление компьютером отозвано")
            return
        }
        guard !isPaused else { return }
        guard !automationSuspended else { return }
        if let captureStartedAt, preview.frame == nil,
           ProcessInfo.processInfo.systemUptime - captureStartedAt > 30 {
            stop()
            status = "Камера не передаёт изображение. Закройте другие приложения с камерой и запустите снова"
            return
        }
        if let lastFaceTime, ProcessInfo.processInfo.systemUptime - lastFaceTime > 0.8 {
            setFaceVisible(false)
            if calibrated { resetTracking() }
            setStatus("Лицо не видно. Смотрите в камеру для новой калибровки")
        }
    }

    private func setStatus(_ value: String) { if status != value { status = value } }
    private func setFaceVisible(_ value: Bool) { if faceVisible != value { faceVisible = value } }

    private func setProgress(_ value: Double, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastProgressPublish >= 0.2 else { return }
        guard progress != value else { return }
        lastProgressPublish = now
        progress = value
    }

    private func setDoppikoAutomation(_ active: Bool) {
        doppikoAutomationActive = active
        guard isRunning else { return } // An end event never starts the camera.
        guard automationSuspended != active else { return }
        automationSuspended = active
        // Discard velocity, dwell and the old neutral point before AND after
        // automation. A fresh calibration is required before movement resumes.
        resetTracking()
        if isPaused { setStatus("Пауза. Для продолжения нажмите ⌃⇧K или «Продолжить»") }
        else { setStatus(active ? "Курсор управляется Doppiko" : "Смотрите прямо в камеру для калибровки") }
    }

    private static func bounded(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }
}

private extension CameraTracker.Detection {
    var isMultiple: Bool {
        if case .multipleFaces = self { return true }
        return false
    }
}
