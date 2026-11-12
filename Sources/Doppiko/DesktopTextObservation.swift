import AppKit
import ApplicationServices
import Foundation

/// A local observation of one editable accessibility element. A truncated
/// value is context only: it must never be presented as an exact undo copy.
struct DesktopTextObservation: Codable, Hashable {
    let appBundleID: String
    let appName: String
    let windowTitle: String
    let elementRole: String
    /// AXIdentifier when available, otherwise a process-local AX identity.
    /// The ax-runtime form is not a portable locator across application runs.
    let elementID: String
    let elementLabel: String
    let value: String
    let selectedText: String?
    let valueIsComplete: Bool
    var source: String = "accessibility"
}

@MainActor
enum DesktopTextObserver {
    static func focused(allowOwnProcess: Bool = false) -> DesktopTextObservation? {
        guard AXIsProcessTrusted(), let application = NSWorkspace.shared.frontmostApplication,
              !application.isTerminated,
              allowOwnProcess || application.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }

        let access = FocusedTextAXAccess()
        let app = AXUIElementCreateApplication(application.processIdentifier)
        guard let element = access.element(app, kAXFocusedUIElementAttribute as CFString),
              let role = access.string(element, kAXRoleAttribute as CFString),
              ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) else { return nil }

        // Inspect the secure/protected markers before asking for any value.
        // Wrapped text controls can expose protection on a parent instead.
        var ancestor: AXUIElement? = element
        var window: AXUIElement?
        var reachedBoundary = false
        for _ in 0..<12 {
            guard let current = ancestor else { reachedBoundary = true; break }
            let subrole = access.string(current, kAXSubroleAttribute as CFString) ?? ""
            if subrole == "AXSecureTextField" || subrole.lowercased().contains("secure") { return nil }
            if let protected = access.value(current, NSAccessibility.Attribute.containsProtectedContent.rawValue as CFString) as? NSNumber,
               protected.boolValue { return nil }
            let currentRole = access.string(current, kAXRoleAttribute as CFString) ?? ""
            if currentRole == "AXWindow" { window = current; reachedBoundary = true; break }
            if currentRole == "AXApplication" { reachedBoundary = true; break }
            ancestor = access.element(current, kAXParentAttribute as CFString)
        }
        guard reachedBoundary, !access.failed else { return nil }

        let description = access.string(element, kAXDescriptionAttribute as CFString) ?? ""
        let title = description.isEmpty ? access.string(element, kAXTitleAttribute as CFString) ?? "" : ""
        let label = description.isEmpty ? title : description
        let identifier = access.string(element, kAXIdentifierAttribute as CFString) ?? ""
        guard !credentialLabel(label), !credentialLabel(identifier), !access.failed else { return nil }

        // Numeric AX values (sliders, steppers, etc.) are deliberately not
        // converted with String(describing:): only an actual text value counts.
        guard let rawValue = access.string(element, kAXValueAttribute as CFString) else { return nil }
        let boundedValue = bounded(rawValue, maximum: 4_000)
        let rawSelection = access.string(element, kAXSelectedTextAttribute as CFString)
        let boundedSelection = rawSelection.map { bounded($0, maximum: 4_000) }
        let selected = boundedSelection.flatMap { $0.complete ? $0.text : nil }

        if window == nil { window = access.element(app, kAXFocusedWindowAttribute as CFString) }
        let windowTitle = window.flatMap { access.string($0, kAXTitleAttribute as CFString) } ?? ""
        let appName = application.localizedName ?? application.bundleIdentifier ?? "Application"
        guard !access.failed,
              !containsCredential(boundedValue.text),
              !containsCredential(selected ?? ""),
              !containsCredential(label), !containsCredential(identifier),
              !containsCredential(windowTitle), !containsCredential(appName) else { return nil }

        // Reject a mixed observation if the user or an app changed focus
        // during the small sequence of accessibility reads.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
              let stillFocused = access.element(app, kAXFocusedUIElementAttribute as CFString),
              CFEqual(element, stillFocused), !access.failed else { return nil }

        let id = !identifier.isEmpty && identifier.unicodeScalars.count <= 200
            ? identifier : "ax-runtime:\(application.processIdentifier):\(CFHash(element))"
        return DesktopTextObservation(
            appBundleID: application.bundleIdentifier ?? "",
            appName: bounded(appName, maximum: 120).text,
            windowTitle: bounded(windowTitle, maximum: 240).text,
            elementRole: role,
            elementID: id,
            elementLabel: bounded(label, maximum: 200).text,
            value: boundedValue.text,
            selectedText: selected,
            valueIsComplete: boundedValue.complete
        )
    }

    private static func containsCredential(_ text: String) -> Bool {
        ConversationMemory.sanitized(text) != text
    }

    private static func credentialLabel(_ text: String) -> Bool {
        let lower = text.lowercased().replacingOccurrences(of: "_", with: " ")
        return ["password", "passphrase", "passcode", "парол", "api key", "apikey", "access token", "secret key", "секретный ключ"].contains(where: lower.contains)
    }

    /// Scalar bounds also impose a byte ceiling, unlike a character count
    /// where one combining sequence can contain arbitrarily many scalars.
    private static func bounded(_ text: String, maximum: Int) -> (text: String, complete: Bool) {
        let scalars = text.unicodeScalars
        let end = scalars.index(scalars.startIndex, offsetBy: maximum, limitedBy: scalars.endIndex) ?? scalars.endIndex
        return (String(scalars[..<end]), end == scalars.endIndex)
    }
}

/// The total read has a small wall-clock budget. Unsupported optional AX
/// attributes are fine; a messaging failure or exhausted budget fails closed.
@MainActor
private final class FocusedTextAXAccess {
    private let deadline = ProcessInfo.processInfo.systemUptime + 0.12
    private(set) var failed = false

    func value(_ element: AXUIElement, _ attribute: CFString) -> CFTypeRef? {
        guard !failed else { return nil }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { failed = true; return nil }
        guard AXUIElementSetMessagingTimeout(element, Float(min(0.1, max(0.001, remaining)))) == .success else {
            failed = true; return nil
        }
        var result: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &result)
        switch error {
        case .success: return result
        case .attributeUnsupported, .noValue: return nil
        default: failed = true; return nil
        }
    }

    func string(_ element: AXUIElement, _ attribute: CFString) -> String? {
        value(element, attribute) as? String
    }

    func element(_ source: AXUIElement, _ attribute: CFString) -> AXUIElement? {
        guard let result = value(source, attribute), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }
}
