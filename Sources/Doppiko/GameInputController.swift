import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// One input lane, several simultaneous role leases. UI ownership stays on
/// MainActor; releases/deadlines run on a separate queue even if UI is blocked.
@MainActor
final class GameInputController {
    private let core: GameInputSessionCore
    private let resolveTarget: @MainActor (String, pid_t?) -> pid_t?
    private let environment: @Sendable (pid_t) -> GameInputEnvironment
    private let native: Bool
    private var monitors: [Any] = []
    private var cursors: [GameInputRole: DesktopAIPointer] = [:]
    private var visualTasks: [Task<Void, Never>] = []
    private var visualGeneration = UUID()
    private var performingGeneration: UUID?
    private var focusWaitGeneration: UUID?
    private var focusWaitInputGeneration = UUID()
    private var focusWaitEscapePressed = false
    private var preferences = AICursorPreferences()
    private var language: AppLanguage = .english
    private var reducedMotion = false

    init(io: GameInputIO? = nil, resolveTarget: (@MainActor (String, pid_t?) -> pid_t?)? = nil,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         automaticallySchedules: Bool = true) {
        self.native = io == nil
        let inputIO = io ?? NativeGameInput.makeIO()
        environment = inputIO.environment
        core = GameInputSessionCore(io: inputIO, clock: clock, automaticallySchedules: automaticallySchedules)
        self.resolveTarget = resolveTarget ?? { bundle, requested in
            if let requested {
                guard requested > 0, let app = NSRunningApplication(processIdentifier: requested),
                      !app.isTerminated, app.bundleIdentifier == bundle else { return nil }
                return requested
            }
            if let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated, app.bundleIdentifier == bundle {
                return app.processIdentifier
            }
            let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).filter { !$0.isTerminated }
            return candidates.count == 1 ? candidates[0].processIdentifier : nil
        }
    }
    deinit { core.stop(); for monitor in monitors { NSEvent.removeMonitor(monitor) } }

    func configure(preferences: AICursorPreferences, language: AppLanguage, reducedMotion: Bool) {
        self.preferences = preferences; self.language = language; self.reducedMotion = reducedMotion
    }
    var statusString: String {
        focusWaitGeneration == nil ? core.statusString
            : "{\"status\":\"waiting_for_focus\",\"scope\":\"task_pause\",\"taskComplete\":false,\"heldKeys\":[]}"
    }
    func pollForTesting() { core.poll() }

    func stop() {
        performingGeneration = nil
        focusWaitGeneration = nil
        focusWaitInputGeneration = UUID()
        core.stop()
        clearVisuals()
        removeMonitors()
    }

    /// A local pause owns no keys and makes no API calls. Returning only
    /// authorizes a new observation and plan, never replay of the old lease.
    func waitForFocus(targetBundleID: String, targetPID: pid_t) async throws {
        try Task.checkCancellation()
        guard targetPID > 0, !targetBundleID.isEmpty else { throw GameInputError.invalid("A specific live game target is required.") }
        guard focusWaitGeneration == nil, performingGeneration == nil, !core.isRunning else { throw GameInputError.busy }
        let generation = UUID()
        focusWaitGeneration = generation
        focusWaitEscapePressed = false
        focusWaitInputGeneration = UUID()
        var quietInputGeneration: UUID?
        installMonitors()
        defer {
            if focusWaitGeneration == generation {
                focusWaitGeneration = nil
                removeMonitors()
            }
        }
        while true {
            try Task.checkCancellation()
            guard focusWaitGeneration == generation else { throw CancellationError() }
            if native, !AXIsProcessTrusted() {
                throw GameInputError.invalid("Game keyboard control requires Doppiko's existing Accessibility permission.")
            }
            guard resolveTarget(targetBundleID, targetPID) == targetPID else {
                throw GameInputError.interrupted("The original target game exited or no longer matches its process. No replacement game was selected.")
            }
            let state = environment(targetPID)
            if state.screenLocked { throw GameInputError.interrupted("Mac locked while game control was paused.") }
            if state.emergencyStop || focusWaitEscapePressed { throw GameInputError.interrupted("Escape stopped the paused game task.") }
            if !state.targetAlive { throw GameInputError.interrupted("The original target game exited while control was paused.") }
            if state.frontmostPID == targetPID, !state.otherPhysicalKeysHeld, state.physicalHeldKeys.isEmpty {
                // A click that brings the game back must finish before control
                // can resume. Two unchanged polls establish a quiet interval;
                // native input events also reset it even between polls.
                if quietInputGeneration == focusWaitInputGeneration { return }
                quietInputGeneration = focusWaitInputGeneration
            } else {
                quietInputGeneration = nil
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    func perform(_ request: GameInputRequest, snapshot: DesktopSnapshot? = nil, targetPID: pid_t? = nil) async throws -> String {
        switch request.action {
        case .release: stop(); return "{\"status\":\"released\",\"scope\":\"input_lease\",\"taskComplete\":false,\"message\":\"Doppiko-owned game keys released. This does not complete the user's game task.\"}"
        case .status: return statusString
        case .perform: break
        }
        try Task.checkCancellation()
        guard let bundle = request.targetBundleID, !bundle.isEmpty, bundle.utf8.count <= 200,
              bundle.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || ".-_".unicodeScalars.contains($0) }) else {
            throw GameInputError.invalid("A valid explicit targetBundleID is required.")
        }
        let leases = try GameInputPolicy.leases(request.roles)
        guard let pid = resolveTarget(bundle, targetPID) else {
            throw GameInputError.invalid("The requested live game could not be identified unambiguously. No input was sent and no application was activated.")
        }
        if native, !AXIsProcessTrusted() { throw GameInputError.invalid("Game keyboard control requires Doppiko's existing Accessibility permission.") }
        let pointerTarget = try request.pointer.map { point in
            guard let snapshot else { throw GameInputError.invalid("Moving the game pointer requires a current screenshot.") }
            return try snapshot.globalPoint(x: point.x, y: point.y)
        }
        var points: [GameInputRole: CGPoint] = [:]
        for role in request.roles {
            guard (role.x == nil) == (role.y == nil) else { throw GameInputError.invalid("A visual role target needs both x and y.") }
            if let x = role.x, let y = role.y {
                guard let snapshot else { throw GameInputError.invalid("Role target coordinates need the current full screenshot.") }
                points[role.role] = try snapshot.globalPoint(x: x, y: y)
            }
        }
        guard performingGeneration == nil, focusWaitGeneration == nil, !core.isRunning else { throw GameInputError.busy }
        let generation = UUID()
        performingGeneration = generation
        installMonitors(movesMouse: pointerTarget != nil)
        visualGeneration = generation
        showVisuals(request.roles, points: points, generation: generation)
        defer {
            if performingGeneration == generation {
                performingGeneration = nil
                clearVisuals(); removeMonitors()
            }
        }
        let core = self.core
        return try await withTaskCancellationHandler(operation: {
            try await core.run(targetPID: pid, bundle: bundle, roles: leases, pointer: pointerTarget, generation: generation)
        }, onCancel: { core.stop(generation: generation) })
    }

    private func showVisuals(_ roles: [GameInputRoleCommand], points: [GameInputRole: CGPoint], generation: UUID) {
        for role in roles {
            guard let point = points[role.role] else { continue }
            let pointer = DesktopAIPointer()
            pointer.configure(preferences: preferences, language: language)
            pointer.begin(at: point, reducedMotion: reducedMotion)
            let name: String
            switch role.role {
            case .steering: name = language.text("Steering", "Руль")
            case .speed: name = language.text("Speed", "Скорость")
            case .auxiliary: name = language.text("Assist", "Помощник")
            }
            let detail = AICursorCaptionPolicy.text(role.caption ?? role.keys.joined(separator: " + "))
            pointer.showCaption(text: name + (detail.isEmpty ? "" : " · " + detail), kind: .action)
            cursors[role.role] = pointer
            visualTasks.append(Task { @MainActor [weak self, weak pointer] in
                try? await Task.sleep(nanoseconds: UInt64(role.durationSeconds * 1_000_000_000))
                guard !Task.isCancelled, let self, self.visualGeneration == generation else { return }
                pointer?.end(immediate: self.reducedMotion)
                self.cursors[role.role] = nil
            })
        }
    }
    private func clearVisuals() {
        visualGeneration = UUID()
        for task in visualTasks { task.cancel() }
        visualTasks = []
        for cursor in cursors.values { cursor.end() }
        cursors = [:]
    }
    private func installMonitors(movesMouse: Bool = false) {
        guard native, monitors.isEmpty else { return }
        // Keyboard-only plans let the user move the pointer independently.
        var mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown,
            .otherMouseDown, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        if movesMouse { mask.insert(.mouseMoved) }
        let core = self.core
        let waiting = focusWaitGeneration
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { event in
            if !NativeGameInput.isOwn(event) {
                core.interrupt("User or another controller took over input.", at: event.timestamp)
                if let waiting {
                    let escaped = event.type == .keyDown && event.keyCode == 53
                    Task { @MainActor [weak self] in
                        guard let self, self.focusWaitGeneration == waiting else { return }
                        self.focusWaitInputGeneration = UUID()
                        if escaped { self.focusWaitEscapePressed = true }
                    }
                }
            }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            if !NativeGameInput.isOwn(event) {
                core.interrupt("User input took over the game controls.", at: event.timestamp)
                if let waiting {
                    let escaped = event.type == .keyDown && event.keyCode == 53
                    Task { @MainActor [weak self] in
                        guard let self, self.focusWaitGeneration == waiting else { return }
                        self.focusWaitInputGeneration = UUID()
                        if escaped { self.focusWaitEscapePressed = true }
                    }
                }
            }
            return event
        }) { monitors.append(local) }
    }
    private func removeMonitors() { for monitor in monitors { NSEvent.removeMonitor(monitor) }; monitors = [] }
}

/// Thread-safe control state. Only this object posts key transitions. A role
/// expiry releases a key only when no other active role still owns it.
private final class GameInputSessionCore: @unchecked Sendable {
    private struct ActiveRole { let lease: GameRoleLease; let deadline: TimeInterval }
    private struct Session {
        let generation: UUID
        let pid: pid_t
        let bundle: String
        let started: TimeInterval
        var pointer: CGPoint?
        var pointerStart: CGPoint
        var lastPoint: CGPoint
        var pointerReached: Bool
        let pointerDuration: TimeInterval
        var roles: [ActiveRole]
        let continuation: CheckedContinuation<String, Error>
    }
    private let lock = NSRecursiveLock()
    private let io: GameInputIO
    private let clock: @Sendable () -> TimeInterval
    private let automaticallySchedules: Bool
    private let queue = DispatchQueue(label: "app.doppiko.game-input.deadlines", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var session: Session?
    private var owned: Set<GameInputKey> = []
    private var postedInSession: Set<GameInputKey> = []
    private var keyDownCount = 0
    private var controlledSeconds: TimeInterval = 0
    private var lastControlAccounting: TimeInterval?
    private var controlAccountingDeadline: TimeInterval?
    private var lastStatus = "idle"

    init(io: GameInputIO, clock: @escaping @Sendable () -> TimeInterval, automaticallySchedules: Bool) {
        self.io = io; self.clock = clock; self.automaticallySchedules = automaticallySchedules
    }
    deinit { timer?.cancel(); for key in owned { io.send(key, false) } }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return session != nil }
    var statusString: String {
        lock.lock(); defer { lock.unlock() }
        var object: [String: Any] = ["status": session == nil ? lastStatus : "running", "scope": "input_lease", "taskComplete": false,
            "heldKeys": owned.map(\.rawValue).sorted(), "roles": session?.roles.map { $0.lease.role.rawValue } ?? []]
        if let session {
            object["targetBundleID"] = session.bundle
            object["targetPID"] = session.pid
            object["elapsedSeconds"] = max(0, clock() - session.started)
        }
        return Self.json(object)
    }

    func run(targetPID: pid_t, bundle: String, roles: [GameRoleLease], pointer: CGPoint?, generation: UUID) async throws -> String {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock(); defer { lock.unlock() }
            guard session == nil else { continuation.resume(throwing: GameInputError.busy); return }
            guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
            let initial = io.environment(targetPID)
            if let reason = invalidEnvironment(initial, targetPID: targetPID, initial: true) {
                continuation.resume(throwing: reason); return
            }
            let now = clock()
            guard now.isFinite else { continuation.resume(throwing: GameInputError.invalid("Invalid input clock.")); return }
            guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
            postedInSession = []
            keyDownCount = 0
            controlledSeconds = 0
            lastControlAccounting = now
            controlAccountingDeadline = nil
            let start = pointer == nil ? CGPoint.zero : io.pointerLocation()
            guard let start, pointer == nil || io.move != nil else {
                continuation.resume(throwing: GameInputError.invalid("The native pointer is unavailable.")); return
            }
            session = .init(generation: generation, pid: targetPID, bundle: bundle, started: now,
                pointer: pointer, pointerStart: start, lastPoint: start, pointerReached: false,
                pointerDuration: min(0.22, (roles.map(\.duration).max() ?? 0.05) * 0.65),
                roles: roles.map { .init(lease: $0, deadline: now + $0.duration) }, continuation: continuation)
            lastStatus = "running"
            apply(GameInputPolicy.combined(roles, bundle: bundle), targetPID: targetPID)
            guard session?.generation == generation else { return }
            if automaticallySchedules {
                let ticker = DispatchSource.makeTimerSource(queue: queue)
                ticker.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(1))
                ticker.setEventHandler { [weak self] in self?.poll(generation: generation) }
                timer = ticker; ticker.resume()
            }
        }
    }
    func poll() { poll(generation: nil) }
    private func poll(generation: UUID?) {
        lock.lock(); defer { lock.unlock() }
        guard var current = session, generation == nil || generation == current.generation else { return }
        let now = clock()
        guard now.isFinite else { finish(error: GameInputError.interrupted("Input clock became unavailable.")); return }
        current.roles.removeAll { now >= $0.deadline }
        session = current
        // Release expired keys BEFORE querying AX: deadlines must not wait
        // for a stalled UI or accessibility server.
        let desired = GameInputPolicy.combined(current.roles.map(\.lease), bundle: current.bundle)
        release(owned.subtracting(desired))
        if current.roles.isEmpty { finish(error: nil); return }
        if let reason = invalidEnvironment(io.environment(current.pid), targetPID: current.pid, initial: false) {
            finish(error: reason); return
        }
        apply(desired, targetPID: current.pid)
        guard session?.generation == current.generation, let destination = current.pointer,
              !current.pointerReached, !owned.isEmpty else { return }
        let fraction = min(1, max(0, (now - current.started) / current.pointerDuration))
        let eased = fraction * fraction * (3 - 2 * fraction)
        let point = CGPoint(x: current.pointerStart.x + (destination.x - current.pointerStart.x) * eased,
                            y: current.pointerStart.y + (destination.y - current.pointerStart.y) * eased)
        guard io.move?(point, current.lastPoint) == true else {
            finish(error: GameInputError.invalid("Unable to post the game pointer event.")); return
        }
        current.lastPoint = point
        current.pointerReached = fraction >= 1
        session = current
    }
    func stop(generation: UUID? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard generation == nil || session?.generation == generation else { return }
        finish(error: CancellationError())
    }
    func interrupt(_ reason: String, at timestamp: TimeInterval? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard let current = session, timestamp == nil || timestamp! >= current.started else { return }
        finish(error: GameInputError.interrupted(reason))
    }

    private func invalidEnvironment(_ state: GameInputEnvironment, targetPID: pid_t, initial: Bool) -> GameInputError? {
        if state.screenLocked { return .interrupted("Mac locked; owned game keys released.") }
        if state.emergencyStop { return .interrupted("Escape stopped game input; owned keys released.") }
        if !state.targetAlive { return .interrupted("The target game exited; owned keys released.") }
        if state.otherPhysicalKeysHeld || !(initial ? state.physicalHeldKeys : state.physicalHeldKeys.subtracting(postedInSession)).isEmpty {
            // A held activation modifier or menu click predates this lease.
            // Reobserve after release. Actual takeover during a lease still stops it.
            return initial ? .inputBusy(targetPID: targetPID) : .interrupted("User input took over the game controls.")
        }
        if state.frontmostPID != targetPID { return .focusLost(targetPID: targetPID) }
        return nil
    }
    private func apply(_ desired: Set<GameInputKey>, targetPID: pid_t) {
        release(owned.subtracting(desired))
        for key in desired.subtracting(owned).sorted(by: { $0.code < $1.code }) {
            guard session != nil else { return }
            // Never trust a focus observation made before another key-down.
            if let reason = invalidEnvironment(io.environment(targetPID), targetPID: targetPID, initial: false) {
                finish(error: reason); return
            }
            owned.insert(key)
            updateControlAccountingDeadline()
            postedInSession.insert(key)
            keyDownCount += 1
            io.send(key, true)
        }
    }
    private func release(_ keys: Set<GameInputKey>) {
        accountControlTime()
        for key in keys.sorted(by: { $0.code < $1.code }) { owned.remove(key); io.send(key, false) }
        updateControlAccountingDeadline()
    }
    private func updateControlAccountingDeadline() {
        controlAccountingDeadline = session?.roles.filter { !$0.lease.keys.isDisjoint(with: owned) }.map(\.deadline).max()
    }
    private func accountControlTime() {
        let now = clock()
        guard now.isFinite else { return }
        if let previous = lastControlAccounting, let deadline = controlAccountingDeadline, !owned.isEmpty {
            // Late polling is not authorized gameplay time. In particular a
            // stalled deadline queue must not satisfy the user's long task
            // duration using time beyond this short lease.
            controlledSeconds += max(0, min(now, deadline) - previous)
        }
        lastControlAccounting = now
    }
    private func finish(error: Error?) {
        guard let current = session else { return }
        session = nil
        timer?.setEventHandler {}; timer?.cancel(); timer = nil
        release(owned)
        postedInSession = []
        lastControlAccounting = nil
        lastStatus = error == nil ? "completed" : "stopped"
        if let error { current.continuation.resume(throwing: error) }
        else {
            current.continuation.resume(returning: Self.json(["status": "completed", "scope": "input_lease",
                "taskComplete": false, "requiresObservation": true, "keyDownCount": keyDownCount,
                "controlledSeconds": controlledSeconds, "targetBundleID": current.bundle,
                "elapsedSeconds": max(0, clock() - current.started), "heldKeys": [],
                "pointerRequested": current.pointer != nil, "pointerReached": current.pointerReached,
                "message": "Owned keys released. Inspect the fresh game frame before the next action."]))
        }
    }
    private static func json(_ value: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

private enum NativeGameInput {
    private static let keyLookup = Dictionary(uniqueKeysWithValues: GameInputKey.allCases.map { ($0.code, $0) })
    private static let tag: Int64 = 0x444F505047414D45
    static func isOwn(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent else { return false }
        return cg.getIntegerValueField(.eventSourceUserData) == tag
            || cg.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
    }
    static func makeIO() -> GameInputIO {
        let emitter = NativeGameKeyEmitter(tag: tag)
        return .init(send: { emitter.send($0, down: $1) }, pointerLocation: { CGEvent(source: nil)?.location }, move: { point, previous in
            guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else { return false }
            event.setIntegerValueField(.eventSourceUserData, value: tag)
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - previous.x).rounded()))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - previous.y).rounded()))
            event.post(tap: .cghidEventTap)
            return true
        }, environment: { pid in
            let system = AXUIElementCreateSystemWide()
            _ = AXUIElementSetMessagingTimeout(system, 0.015)
            var application: CFTypeRef?
            var front: pid_t?
            if AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &application) == .success,
               let application, CFGetTypeID(application) == AXUIElementGetTypeID() {
                var value: pid_t = 0
                if AXUIElementGetPid(application as! AXUIElement, &value) == .success { front = value }
            }
            let dictionary = CGSessionCopyCurrentDictionary() as? [String: Any]
            var physical: Set<GameInputKey> = []
            var other = false
            for code in CGKeyCode(0)...CGKeyCode(127) where CGEventSource.keyState(.hidSystemState, key: code) {
                if let key = keyLookup[code] { physical.insert(key) }
                else if code != 53, code != 57 { other = true }
            }
            if CGEventSource.buttonState(.hidSystemState, button: .left)
                || CGEventSource.buttonState(.hidSystemState, button: .right)
                || CGEventSource.buttonState(.hidSystemState, button: .center) { other = true }
            let alive = kill(pid, 0) == 0 || errno == EPERM
            return .init(frontmostPID: front, screenLocked: dictionary?["CGSSessionScreenIsLocked"] as? Bool ?? false,
                emergencyStop: CGEventSource.keyState(.hidSystemState, key: 53),
                physicalHeldKeys: physical, targetAlive: alive, otherPhysicalKeysHeld: other)
        })
    }
}
private final class NativeGameKeyEmitter: @unchecked Sendable {
    private let lock = NSLock()
    private let tag: Int64
    private var shiftHeld = false
    init(tag: Int64) { self.tag = tag }
    func send(_ key: GameInputKey, down: Bool) {
        lock.lock(); defer { lock.unlock() }
        if key == .shift { shiftHeld = down }
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: down) else { return }
        event.flags = shiftHeld ? .maskShift : []
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        event.post(tap: .cghidEventTap)
    }
}
