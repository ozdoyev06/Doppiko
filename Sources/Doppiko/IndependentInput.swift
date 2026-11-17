import AppKit
import ApplicationServices
import CoreGraphics

enum IndependentInputError: LocalizedError {
    case unsupported(String), unavailable(String), readUnavailable(Int32), failed(Int32)
    var errorDescription: String? {
        switch self {
        case .unsupported(let reason):
            return reason + " Inspect a fresh screen. Use ordinary computer input with the current pointer appearance instead of repeating this unsupported accessibility helper."
        case .unavailable(let reason): return reason
        case .readUnavailable(let code):
            return "The application did not expose a readable accessibility target (code \(code)). No accessibility mutation was attempted."
        case .failed(let code):
            return "Accessibility could not complete the action (code \(code)). Inspect the current screen before retrying; no system mouse fallback was used."
        }
    }
}

enum IndependentClickPlan: Equatable { case press, showMenu, focusText, unsupported }

/// Selection policy is deliberately narrower than 'press any ancestor'. A
/// label may resolve to its button, never to an arbitrary window/container.
enum IndependentInputPolicy {
    static let activatableRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem",
        "AXLink", "AXPopUpButton", "AXDisclosureTriangle", "AXMenuButton", "AXTab"]
    static func clickPlan(role: String, actions: Set<String>, enabled: Bool, protected: Bool,
                          focusSettable: Bool, button: CGMouseButton, count: Int) -> IndependentClickPlan {
        guard enabled, !protected, count == 1 else { return .unsupported }
        if button == .right { return actions.contains(kAXShowMenuAction as String) ? .showMenu : .unsupported }
        guard button == .left else { return .unsupported }
        if ["AXTextField", "AXTextArea", "AXComboBox"].contains(role), focusSettable { return .focusText }
        return activatableRoles.contains(role) && actions.contains(kAXPressAction as String) ? .press : .unsupported
    }

    /// Match native click semantics: follow the clicked control's owner,
    /// never a stale app remembered before this accessibility action.
    static func activationProcessID(for outcome: IndependentClickOutcome, frontmostProcessID: pid_t?) -> pid_t? {
        outcome.processID == frontmostProcessID ? nil : outcome.processID
    }

    static func keyboardTargetIsValid(expectedProcessID: pid_t?, frontmostProcessID: pid_t?) -> Bool {
        guard let expectedProcessID else { return true }
        return expectedProcessID == frontmostProcessID
    }

    static func scrollValue(current: Double, minimum: Double, maximum: Double, delta: Int) -> Double? {
        guard current.isFinite, minimum.isFinite, maximum.isFinite, minimum < maximum,
              delta != 0, (-1200...1200).contains(delta) else { return nil }
        let fraction = min(0.4, max(0.025, Double(abs(delta)) / 2000))
        let next = current + (maximum - minimum) * fraction * (delta > 0 ? 1 : -1)
        return min(maximum, max(minimum, next))
    }
}

enum IndependentActivationStatus: Equatable { case ready, waiting, foregroundChanged, timedOut }

/// A pure observation policy shared by the bounded native wait and tests.
/// A control may open another application; never drag focus back from it.
struct IndependentActivationWait {
    let outcome: IndependentClickOutcome
    let originalFrontmostProcessID: pid_t?
    let ownProcessID: pid_t
    let startedAt: TimeInterval
    var timeout: TimeInterval = 0.65

    func observe(frontmostProcessID: pid_t?, now: TimeInterval) -> IndependentActivationStatus {
        if IndependentInputPolicy.activationProcessID(for: outcome, frontmostProcessID: frontmostProcessID) == nil { return .ready }
        if let current = frontmostProcessID, current != originalFrontmostProcessID, current != ownProcessID {
            return .foregroundChanged
        }
        return now - startedAt >= timeout ? .timedOut : .waiting
    }
}

enum IndependentClickOutcome: Equatable {
    case activated(processID: pid_t), menuShown(processID: pid_t), textFocused(processID: pid_t)
    case applicationClickDispatched(processID: pid_t, windowID: CGWindowID)
    var processID: pid_t {
        switch self {
        case .activated(let pid), .menuShown(let pid), .textFocused(let pid), .applicationClickDispatched(let pid, _): return pid
        }
    }
    var toolResult: String {
        switch self {
        case .activated: return "Activated the accessibility control without moving the user's pointer. Inspect a fresh screenshot before continuing."
        case .menuShown: return "Opened the control's accessibility context menu without moving the user's pointer. Inspect the menu."
        case .textFocused: return "Focused the editable field through accessibility. The caret was NOT positioned at the requested pixel and no text was selected. Use explicit keyboard selection before replacing text; inspect the focused field first."
        case .applicationClickDispatched: return "Dispatched one native application-directed click to the verified visible window without moving the user's pointer. Event delivery has no acknowledgement: inspect the fresh screen/native UI before claiming success or repeating it."
        }
    }
}

/// An explicit application-directed input helper, not the AI pointer's input
/// backend. Both pointer appearances use normal native computer input. Here,
/// unsupported single AX clicks may use a verified application event without
/// moving or hiding the user's physical mouse.
enum IndependentDesktopInput {
    static func click(at point: CGPoint, button: CGMouseButton, count: Int) async throws -> IndependentClickOutcome {
        let intent = await NativeApplicationInput.captureIntent(at: point)
        let work = Task.detached(priority: .userInitiated) { try clickSynchronously(at: point, button: button, count: count) }
        do {
            return try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        } catch let error as IndependentInputError {
            guard NativeApplicationInputPolicy.allowsFallback(after: error, button: button, count: count) else { throw error }
            return try await NativeApplicationInput.click(at: point, button: button, count: count, intent: intent)
        }
    }

    private static func clickSynchronously(at point: CGPoint, button: CGMouseButton, count: Int) throws -> IndependentClickOutcome {
        guard count == 1, button != .center else {
            throw IndependentInputError.unsupported("Double/middle clicks require ordinary native computer input.")
        }
        let access = IndependentAXAccess()
        var element: AXUIElement? = try access.element(at: point)
        for _ in 0..<8 {
            guard let current = element else { break }
            let role = try access.string(current, kAXRoleAttribute) ?? ""
            if ["AXWindow", "AXApplication"].contains(role) { break }
            let subrole = try access.string(current, kAXSubroleAttribute) ?? ""
            let protectedFlag = try access.number(current, NSAccessibility.Attribute.containsProtectedContent.rawValue)
            let protected = subrole.lowercased().contains("secure") || protectedFlag?.boolValue == true
            if protected { throw IndependentInputError.unavailable("Protected fields cannot be controlled. Do not enter passwords or handle secrets.") }
            let enabled = (try access.number(current, kAXEnabledAttribute))?.boolValue != false
            if !enabled { throw IndependentInputError.unavailable("The target control is disabled. No action was performed.") }
            let actions = try access.actions(current)
            let isText = ["AXTextField", "AXTextArea", "AXComboBox"].contains(role)
            let focusSettable = isText ? try access.isSettable(current, kAXFocusedAttribute) : false
            let plan = IndependentInputPolicy.clickPlan(role: role, actions: actions, enabled: enabled, protected: protected,
                focusSettable: focusSettable, button: button, count: count)
            var pid: pid_t = 0
            if plan != .unsupported {
                guard AXUIElementGetPid(current, &pid) == .success, pid > 0 else {
                    throw IndependentInputError.failed(AXError.invalidUIElement.rawValue)
                }
            }
            switch plan {
            case .press:
                try access.perform(current, kAXPressAction)
                return .activated(processID: pid)
            case .showMenu:
                try access.perform(current, kAXShowMenuAction)
                return .menuShown(processID: pid)
            case .focusText:
                try access.set(current, kAXFocusedAttribute, value: NSNumber(value: true))
                return .textFocused(processID: pid)
            case .unsupported:
                element = try access.element(current, kAXParentAttribute)
            }
        }
        throw IndependentInputError.unsupported("This target does not expose an accessible click action.")
    }

    static func scroll(at point: CGPoint, deltaX: Int, deltaY: Int) async throws -> String {
        let work = Task.detached(priority: .userInitiated) { try scrollSynchronously(at: point, deltaX: deltaX, deltaY: deltaY) }
        return try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
    }

    private static func scrollSynchronously(at point: CGPoint, deltaX: Int, deltaY: Int) throws -> String {
        let access = IndependentAXAccess()
        let hit = try access.element(at: point)
        // Resolve both axes before making the first change, so unsupported
        // diagonals do not partially scroll and then invite a blind retry.
        var operations: [(AXUIElement, Double)] = []
        for (delta, attribute) in [(deltaY, kAXVerticalScrollBarAttribute), (deltaX, kAXHorizontalScrollBarAttribute)] where delta != 0 {
            var node: AXUIElement? = hit
            var operation: (AXUIElement, Double)?
            for _ in 0..<10 {
                guard let current = node else { break }
                if let bar = try access.element(current, attribute),
                   try access.isSettable(bar, kAXValueAttribute),
                   let value = try access.number(bar, kAXValueAttribute)?.doubleValue,
                   let min = try access.number(bar, kAXMinValueAttribute)?.doubleValue,
                   let max = try access.number(bar, kAXMaxValueAttribute)?.doubleValue,
                   let next = IndependentInputPolicy.scrollValue(current: value, minimum: min, maximum: max, delta: delta) {
                    operation = (bar, next); break
                }
                node = try access.element(current, kAXParentAttribute)
            }
            guard let operation else {
                throw IndependentInputError.unsupported("This region does not expose an adjustable accessibility scrollbar.")
            }
            operations.append(operation)
        }
        for (index, operation) in operations.enumerated() {
            do { try access.set(operation.0, kAXValueAttribute, value: NSNumber(value: operation.1)) }
            catch {
                if index > 0 { throw IndependentInputError.unsupported("One scroll axis already changed; the next axis failed. Inspect before continuing.") }
                throw error
            }
        }
        return "Scrolled through the native accessibility scrollbar without moving the user's pointer. The amount is proportional, not an exact pixel distance; inspect a fresh screenshot."
    }
}

private final class IndependentAXAccess {
    private let deadline = ProcessInfo.processInfo.systemUptime + 0.65
    private func ready(_ element: AXUIElement, mutation: Bool = false) throws {
        try Task.checkCancellation()
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else {
            if mutation { throw IndependentInputError.failed(AXError.cannotComplete.rawValue) }
            throw IndependentInputError.readUnavailable(AXError.cannotComplete.rawValue)
        }
        // Reads stay short. Native AXPress can include the control's highlight
        // cycle (>100ms for a standard NSButton); timing it out sooner can
        // report failure after the action actually ran. Mutations use only the
        // remaining bounded transaction budget and are never retried here.
        let error = AXUIElementSetMessagingTimeout(element, Float(mutation ? remaining : min(0.10, remaining)))
        guard error == .success else {
            if mutation { throw IndependentInputError.failed(error.rawValue) }
            throw IndependentInputError.readUnavailable(error.rawValue)
        }
    }
    func element(at point: CGPoint) throws -> AXUIElement {
        guard point.x.isFinite, point.y.isFinite else { throw IndependentInputError.unsupported("Invalid target coordinates.") }
        let system = AXUIElementCreateSystemWide()
        try ready(system)
        var result: AXUIElement?
        let error = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &result)
        guard error == .success, let result else {
            if [.noValue, .notImplemented].contains(error) { throw IndependentInputError.unsupported("No accessibility control exists at this point.") }
            throw IndependentInputError.readUnavailable(error.rawValue)
        }
        return result
    }
    private func value(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
        try ready(element)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if error == .attributeUnsupported || error == .noValue { return nil }
        guard error == .success else { throw IndependentInputError.readUnavailable(error.rawValue) }
        return value
    }
    func string(_ element: AXUIElement, _ attribute: String) throws -> String? { try value(element, attribute) as? String }
    func number(_ element: AXUIElement, _ attribute: String) throws -> NSNumber? { try value(element, attribute) as? NSNumber }
    func element(_ element: AXUIElement, _ attribute: String) throws -> AXUIElement? {
        guard let value = try value(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    func actions(_ element: AXUIElement) throws -> Set<String> {
        try ready(element)
        var result: CFArray?
        let error = AXUIElementCopyActionNames(element, &result)
        if error == .notImplemented || error == .actionUnsupported { return [] }
        guard error == .success else { throw IndependentInputError.readUnavailable(error.rawValue) }
        return Set(result as? [String] ?? [])
    }
    func isSettable(_ element: AXUIElement, _ attribute: String) throws -> Bool {
        try ready(element)
        var settable = DarwinBoolean(false)
        let error = AXUIElementIsAttributeSettable(element, attribute as CFString, &settable)
        if error == .attributeUnsupported || error == .noValue { return false }
        guard error == .success else { throw IndependentInputError.readUnavailable(error.rawValue) }
        return settable.boolValue
    }
    func perform(_ element: AXUIElement, _ action: String) throws {
        try ready(element, mutation: true)
        let error = AXUIElementPerformAction(element, action as CFString)
        guard error == .success else { throw IndependentInputError.failed(error.rawValue) }
    }
    func set(_ element: AXUIElement, _ attribute: String, value: CFTypeRef) throws {
        try ready(element, mutation: true)
        let error = AXUIElementSetAttributeValue(element, attribute as CFString, value)
        guard error == .success else { throw IndependentInputError.failed(error.rawValue) }
    }
}
