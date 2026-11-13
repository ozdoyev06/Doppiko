import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct NativeApplicationWindow: Equatable, Sendable {
    let id: CGWindowID
    let processID: pid_t
    let bounds: CGRect
    let visible: Bool
    let alpha: Double
    let sharingState: UInt32?
    init(id: CGWindowID, processID: pid_t, bounds: CGRect, visible: Bool, alpha: Double,
         sharingState: UInt32? = nil) {
        self.id = id; self.processID = processID; self.bounds = bounds
        self.visible = visible; self.alpha = alpha; self.sharingState = sharingState
    }
}

struct NativeApplicationClickIntent: Sendable {
    let processID: pid_t
    let window: NativeApplicationWindow
}

enum NativeApplicationClickMethod: String { case automatic = "auto", application }

enum NativeApplicationInputPolicy {
    static func clickMethod(_ value: Any?, action: String) throws -> NativeApplicationClickMethod {
        // Optional schema fields may arrive as null or on unrelated actions.
        // A click preference must never prevent typing, moving or a batch.
        guard action == "click", let value, !(value is NSNull) else { return .automatic }
        guard let raw = value as? String,
              let method = NativeApplicationClickMethod(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            throw DesktopError.invalidAction("click_method must be auto or application and is valid only for a single click.")
        }
        return method
    }

    static func allowsFallback(after error: IndependentInputError, button: CGMouseButton, count: Int) -> Bool {
        guard count == 1, button == .left || button == .right else { return false }
        switch error {
        case .unsupported: return true
        // This explicit reply means the action is unsupported, not that a
        // delivered action's result is uncertain. Never repeat a timeout.
        case .failed(let code): return code == AXError.actionUnsupported.rawValue
        case .readUnavailable(let code): return recoverableReadFailure(code)
        case .unavailable: return false
        }
    }

    static func recoverableReadFailure(_ code: Int32) -> Bool {
        [AXError.failure, .cannotComplete, .noValue, .notImplemented, .attributeUnsupported]
            .contains { $0.rawValue == code }
    }

    static func targetPermitsInput(role: String, subrole: String, protected: Bool, enabled: Bool) -> Bool {
        enabled && !protected && !role.lowercased().contains("secure") && !subrole.lowercased().contains("secure")
    }

    static func applicationPermitsInput(bundleID: String?, name: String?) -> Bool {
        let bundle = bundleID?.lowercased() ?? ""
        let name = name?.lowercased() ?? ""
        return !["com.apple.loginwindow", "com.apple.securityagent", "com.apple.authkit.authagent",
                 "com.apple.authorizationhost", "com.apple.authenticationservicesui", "com.apple.screensaver.engine"].contains(bundle)
            && !["loginwindow", "securityagent", "authorizationhost"].contains(name)
    }

    static func valid(point: CGPoint, in bounds: CGRect) -> Bool {
        point.x.isFinite && point.y.isFinite && bounds.minX.isFinite && bounds.minY.isFinite
            && bounds.width.isFinite && bounds.height.isFinite && bounds.width > 0 && bounds.height > 0
            && bounds.contains(point)
    }

    static func targetWindow(in windows: [NativeApplicationWindow], processID: pid_t,
                             point: CGPoint, transparentForeignWindowIDs: Set<CGWindowID> = []) -> NativeApplicationWindow? {
        // CGWindowList is front-to-back. Never click through another visible
        // application's window, including when its target app exposes no AX hit.
        for window in windows where window.id != 0 && window.visible && valid(point: point, in: window.bounds) {
            guard window.alpha.isFinite, window.alpha >= 0 else { return nil }
            if window.alpha == 0 { continue }
            if window.processID == processID { return window }
            guard transparentForeignWindowIDs.contains(window.id) else { return nil }
        }
        return nil
    }

    static func targetStillMatches(_ expected: NativeApplicationWindow, windows: [NativeApplicationWindow],
                                   frontmostPID: pid_t?, hitPID: pid_t, point: CGPoint,
                                   transparentForeignWindowIDs: Set<CGWindowID> = []) -> Bool {
        guard expected.processID > 0, expected.processID == frontmostPID, hitPID == expected.processID,
              let current = targetWindow(in: windows, processID: expected.processID, point: point,
                  transparentForeignWindowIDs: transparentForeignWindowIDs),
              current.id == expected.id else { return false }
        return abs(current.bounds.minX - expected.bounds.minX) < 0.5
            && abs(current.bounds.minY - expected.bounds.minY) < 0.5
            && abs(current.bounds.width - expected.bounds.width) < 0.5
            && abs(current.bounds.height - expected.bounds.height) < 0.5
    }

    static func transparentPatchIsProven(sharingState: UInt32?, screenGranted: Bool,
                                         sourceHasAlpha: Bool, rgba: [UInt8]) -> Bool {
        guard screenGranted, sourceHasAlpha, sharingState == 1 || sharingState == 2,
              rgba.count == 3 * 3 * 4 else { return false }
        return stride(from: 3, to: rgba.count, by: 4).allSatisfy { rgba[$0] == 0 }
    }

    /// NSEvent's public foreign-window constructor flips using the primary
    /// screen height, not the foreign window's height. Encode a window-local
    /// Quartz position by anticipating that screen flip. Do not subsequently
    /// assign CGEvent.location: doing so destroys the application-local point.
    static func eventLocation(global point: CGPoint, window: CGRect, mainDisplayHeight: CGFloat) -> CGPoint? {
        guard valid(point: point, in: window), mainDisplayHeight.isFinite, mainDisplayHeight > 0 else { return nil }
        return CGPoint(x: point.x - window.minX, y: mainDisplayHeight - (point.y - window.minY))
    }
}

/// Application-directed events are an additional click method when AX has
/// explicitly reported unsupported or its read-only lookup is unavailable.
/// They never enter the global HID stream,
/// warp/hide the user's pointer, change cursor preferences or retry uncertain
/// AX mutations. CGEvent posting has no acknowledgement: the next screenshot
/// remains responsible for verifying what the target application actually did.
@MainActor
enum NativeApplicationInput {
    static func captureIntent(at point: CGPoint) -> NativeApplicationClickIntent? {
        guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated,
              NativeApplicationInputPolicy.applicationPermitsInput(bundleID: app.bundleIdentifier, name: app.localizedName) else { return nil }
        let stack = verifiedStack(at: point, processID: app.processIdentifier)
        guard let window = NativeApplicationInputPolicy.targetWindow(in: stack.windows, processID: app.processIdentifier,
            point: point, transparentForeignWindowIDs: stack.transparent) else { return nil }
        return NativeApplicationClickIntent(processID: app.processIdentifier, window: window)
    }

    static func click(at point: CGPoint, button: CGMouseButton, count: Int,
                      intent: NativeApplicationClickIntent?) async throws -> IndependentClickOutcome {
        guard count == 1, button == .left || button == .right else {
            throw IndependentInputError.unavailable("Application-directed input currently supports one left or right click. No event was sent.")
        }
        guard DesktopPermissions.accessibilityGranted, !DesktopPermissions.screenLocked,
              !DesktopInputOrigin.stopRequested,
              let intent,
              let application = NSWorkspace.shared.frontmostApplication,
              !application.isTerminated, application.processIdentifier == intent.processID,
              NativeApplicationInputPolicy.applicationPermitsInput(bundleID: application.bundleIdentifier, name: application.localizedName) else {
            throw IndependentInputError.unavailable("The foreground application or unlocked input session is unavailable. No event was sent.")
        }
        let pid = application.processIdentifier
        let initial = try await protectedHit(at: point, expectedPID: pid)
        try Task.checkCancellation()
        let target = intent.window
        let firstStack = verifiedStack(at: point, processID: pid)
        guard NativeApplicationInputPolicy.targetStillMatches(target, windows: firstStack.windows,
                  frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier, hitPID: initial, point: point,
                  transparentForeignWindowIDs: firstStack.transparent),
              let location = NativeApplicationInputPolicy.eventLocation(global: point, window: target.bounds,
                  mainDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height) else {
            throw IndependentInputError.unavailable("The visible target window could not be verified in the foreground application. Inspect a fresh screen; no event was sent.")
        }
        let pair = try makeEvents(location: location, windowNumber: Int(target.id), processID: pid, button: button)
        // Re-read the AX owner/protection after event construction. A new
        // dialog, moved window, disabled control or changed focus cancels down.
        let currentHit = try await protectedHit(at: point, expectedPID: pid)
        try Task.checkCancellation()
        let finalStack = verifiedStack(at: point, processID: pid)
        guard !application.isTerminated, !DesktopPermissions.screenLocked, !DesktopInputOrigin.stopRequested,
              !CGEventSource.buttonState(.combinedSessionState, button: .left),
              !CGEventSource.buttonState(.combinedSessionState, button: .right),
              !CGEventSource.buttonState(.combinedSessionState, button: .center),
              NativeApplicationInputPolicy.targetStillMatches(target, windows: finalStack.windows,
                  frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  hitPID: currentHit, point: point, transparentForeignWindowIDs: finalStack.transparent) else {
            throw IndependentInputError.unavailable("The target or input ownership changed before the click. No event was sent.")
        }
        var downPosted = false
        defer {
            // Always pair our down, including cancellation or a foreground
            // change. Release only into its original live process, never the
            // user's new foreground application or the global event stream.
            if downPosted, !application.isTerminated { pair.up.postToPid(pid) }
        }
        pair.down.postToPid(pid)
        downPosted = true
        try await Task.sleep(for: .milliseconds(40))
        try Task.checkCancellation()
        if DesktopInputOrigin.stopRequested { throw DesktopError.stopped }
        return .applicationClickDispatched(processID: pid, windowID: target.id)
    }

    private static func makeEvents(location: CGPoint, windowNumber: Int, processID: pid_t,
                                   button: CGMouseButton) throws -> (down: CGEvent, up: CGEvent) {
        let number = Int(ProcessInfo.processInfo.systemUptime * 1_000) & 0x3fffffff
        func event(down: Bool) throws -> CGEvent {
            let type: NSEvent.EventType = button == .right
                ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .leftMouseDown : .leftMouseUp)
            guard let native = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil,
                eventNumber: number, clickCount: 1, pressure: down ? 1 : 0), let event = native.cgEvent else {
                throw IndependentInputError.unavailable("A native application click could not be created. No event was sent.")
            }
            // The public NSEvent constructor supplies the actual window
            // association, which CGEvent(mouseEventSource:...) alone lacks.
            event.flags = []
            event.setIntegerValueField(.mouseEventNumber, value: Int64(number))
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(processID))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowNumber))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(windowNumber))
            DesktopInputOrigin.markKeyboardEvent(event)
            return event
        }
        return (try event(down: true), try event(down: false))
    }

    private static func windows() -> [NativeApplicationWindow] {
        guard let values = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return values.compactMap { value in
            guard let pid = (value[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let id = (value[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let rawBounds = value[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary) else { return nil }
            return NativeApplicationWindow(id: id, processID: pid, bounds: bounds,
                visible: (value[kCGWindowIsOnscreen as String] as? Bool) != false,
                alpha: (value[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1,
                sharingState: (value[kCGWindowSharingState as String] as? NSNumber)?.uint32Value)
        }
    }

    private static func verifiedStack(at point: CGPoint, processID: pid_t) -> (windows: [NativeApplicationWindow], transparent: Set<CGWindowID>) {
        let before = windows()
        guard DesktopPermissions.screenGranted,
              let intended = before.firstIndex(where: {
                  $0.processID == processID && $0.visible && $0.alpha > 0
                      && NativeApplicationInputPolicy.valid(point: point, in: $0.bounds)
              }) else { return (before, []) }
        var proven: [CGWindowID: NativeApplicationWindow] = [:]
        // Only an otherwise blocking foreign window ABOVE the intended
        // application is sampled. The tiny image is never saved or sent.
        for window in before[..<intended] where window.processID != processID && window.visible
            && window.alpha > 0 && NativeApplicationInputPolicy.valid(point: point, in: window.bounds) {
            if transparentAtPoint(window: window, point: point) { proven[window.id] = window }
        }
        guard !proven.isEmpty else { return (before, []) }
        let latest = windows()
        let stable = Set(proven.compactMap { element in latest.contains(element.value) ? element.key : nil })
        return (latest, stable)
    }

    private static func transparentAtPoint(window: NativeApplicationWindow, point: CGPoint) -> Bool {
        // CGWindowListCreateImage can return transparent black for an
        // unreadable window. Require granted capture access AND explicitly
        // readable sharing metadata before treating zero alpha as evidence.
        guard DesktopPermissions.screenGranted, window.sharingState == 1 || window.sharingState == 2 else { return false }
        let patch = CGRect(x: floor(point.x) - 1, y: floor(point.y) - 1, width: 3, height: 3)
        guard let image = CGWindowListCreateImage(patch, .optionIncludingWindow, window.id,
                  [.boundsIgnoreFraming, .nominalResolution]), image.width == 3, image.height == 3 else { return false }
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .premultipliedLast, .premultipliedFirst, .last, .first, .alphaOnly: hasAlpha = true
        default: hasAlpha = false
        }
        guard hasAlpha else { return false }
        var pixels = [UInt8](repeating: 0, count: 36)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 3, height: 3,
                bitsPerComponent: 8, bytesPerRow: 12, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: 3, height: 3))
            return true
        }
        guard rendered else { return false }
        return NativeApplicationInputPolicy.transparentPatchIsProven(sharingState: window.sharingState,
            screenGranted: DesktopPermissions.screenGranted, sourceHasAlpha: hasAlpha, rgba: pixels)
    }

    private static func protectedHit(at point: CGPoint, expectedPID: pid_t) async throws -> pid_t {
        let task = Task.detached(priority: .userInitiated) { try NativeApplicationAXGuard.owner(at: point) }
        do { return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() } }
        catch let error as IndependentInputError {
            // Some custom applications, including Telegram, expose no usable
            // AX hit. No mutation happened in this read-only guard. In that
            // case the separately verified unchanged foreground/top Window
            // Server owner is authoritative. Positive protection/disabled
            // findings and unrelated errors are never converted to permission.
            guard case .readUnavailable(let code) = error,
                  NativeApplicationInputPolicy.recoverableReadFailure(code) else { throw error }
            return expectedPID
        }
    }
}

/// Read-only safety validation. Missing optional attributes are normal for a
/// custom canvas; messaging/protection errors are not permission to click it.
private enum NativeApplicationAXGuard {
    static func owner(at point: CGPoint) throws -> pid_t {
        guard point.x.isFinite, point.y.isFinite else { throw IndependentInputError.unavailable("Invalid application click coordinates.") }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.65
        func ready(_ element: AXUIElement) throws {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw IndependentInputError.readUnavailable(AXError.cannotComplete.rawValue) }
            let error = AXUIElementSetMessagingTimeout(element, Float(min(0.06, remaining)))
            guard error == .success else { throw IndependentInputError.readUnavailable(error.rawValue) }
        }
        func value(_ element: AXUIElement, _ key: String) throws -> CFTypeRef? {
            try ready(element)
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
            if status == .attributeUnsupported || status == .noValue { return nil }
            guard status == .success else {
                throw IndependentInputError.readUnavailable(status.rawValue)
            }
            return value
        }
        let system = AXUIElementCreateSystemWide()
        try ready(system)
        var hit: AXUIElement?
        let hitStatus = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit)
        guard hitStatus == .success, let hit else {
            throw IndependentInputError.readUnavailable(hitStatus == .success ? AXError.noValue.rawValue : hitStatus.rawValue)
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(hit, &pid) == .success, pid > 0 else { throw IndependentInputError.unavailable("The target has no valid application owner.") }
        var node: AXUIElement? = hit
        for _ in 0..<16 {
            guard let current = node else { break }
            var currentPID: pid_t = 0
            guard AXUIElementGetPid(current, &currentPID) == .success, currentPID == pid else {
                throw IndependentInputError.unavailable("The accessibility owner changed before the click.")
            }
            let role = try value(current, kAXRoleAttribute) as? String ?? ""
            guard !role.lowercased().contains("secure") else { throw IndependentInputError.unavailable("Protected fields cannot receive application-directed clicks.") }
            let subrole = try value(current, kAXSubroleAttribute) as? String ?? ""
            guard !subrole.lowercased().contains("secure") else { throw IndependentInputError.unavailable("Protected fields cannot receive application-directed clicks.") }
            let protected = (try value(current, NSAccessibility.Attribute.containsProtectedContent.rawValue) as? NSNumber)?.boolValue == true
            guard !protected, !role.lowercased().contains("secure"), !subrole.lowercased().contains("secure") else {
                throw IndependentInputError.unavailable("Protected fields cannot receive application-directed clicks.")
            }
            let enabled = (try value(current, kAXEnabledAttribute) as? NSNumber)?.boolValue != false
            guard NativeApplicationInputPolicy.targetPermitsInput(role: role, subrole: subrole, protected: protected, enabled: enabled) else {
                throw IndependentInputError.unavailable("The target control is disabled. No native event was sent.")
            }
            if role == kAXWindowRole || role == kAXApplicationRole { return pid }
            guard let parent = try value(current, kAXParentAttribute) else {
                throw IndependentInputError.readUnavailable(AXError.noValue.rawValue)
            }
            guard CFGetTypeID(parent) == AXUIElementGetTypeID() else { throw IndependentInputError.unavailable("The accessibility parent was invalid.") }
            node = (parent as! AXUIElement)
        }
        throw IndependentInputError.unavailable("The target protection chain could not be fully verified. No native event was sent.")
    }
}
