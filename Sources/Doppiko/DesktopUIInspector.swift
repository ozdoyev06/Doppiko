import AppKit
import ApplicationServices
import Foundation

struct DesktopUIControl: Encodable, Sendable {
    let index: Int
    let parent: Int?
    let role: String
    let title: String?
    let description: String?
    let identifier: String?
    let enabled: Bool?
    let focused: Bool
    let availableActions: [String]
    let actionsReadComplete: Bool
    let bounds: DesktopUIBounds?
    let globalBounds: DesktopUIBounds?
    let value: String?
    let valueTruncated: Bool
}

struct DesktopUIBounds: Encodable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct DesktopUICoordinateFrame: Encodable, Sendable {
    let kind: String
    let width: Int?
    let height: Int?
    let displayBoundsGlobal: DesktopUIBounds?
    static let global = DesktopUICoordinateFrame(kind: "globalMacPoints", width: nil, height: nil, displayBoundsGlobal: nil)

    static func screenshot(width: Int, height: Int, displayBounds: CGRect) -> Self? {
        guard width > 0, height > 0, displayBounds.minX.isFinite, displayBounds.minY.isFinite,
              displayBounds.width.isFinite, displayBounds.height.isFinite,
              displayBounds.width > 0, displayBounds.height > 0 else { return nil }
        return Self(kind: "fullScreenshotPixels", width: width, height: height,
            displayBoundsGlobal: DesktopUIBounds(x: displayBounds.minX, y: displayBounds.minY,
                width: displayBounds.width, height: displayBounds.height))
    }

    func convert(_ rect: DesktopUIBounds) -> DesktopUIBounds {
        guard let width, let height, let display = displayBoundsGlobal else { return rect }
        return DesktopUIBounds(x: (rect.x - display.x) * Double(width) / display.width,
            y: (rect.y - display.y) * Double(height) / display.height,
            width: rect.width * Double(width) / display.width,
            height: rect.height * Double(height) / display.height)
    }
}

struct DesktopUIInspection: Encodable, Sendable {
    let processID: Int32
    let bundleID: String
    let appName: String
    var frontmostProcessIDAfter: Int32?
    var stale = false
    var coordinateFrame = DesktopUICoordinateFrame.global
    let coordinateSystem = "top-left origin; bounds use coordinateFrame; globalBounds always use macOS AX global desktop points"
    let scope = "frontmost application focused window, or application children when unavailable"
    var controls: [DesktopUIControl] = []
    var omittedProtectedSubtrees = 0
    var truncated = false
    var reasons: [String] = []
    var readFailures: [String] = []
}

enum DesktopUIInspectionPolicy {
    static let maximumNodes = 120
    static let maximumJSONBytes = 16_000
    static let maximumValueScalars = 300

    static func bounded(_ value: String, scalars limit: Int) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.prefix(max(0, limit))))
    }

    static func omitSubtree(role: String, subrole: String, protected: Bool,
                            title: String = "", description: String = "", identifier: String = "") -> Bool {
        if protected || role.lowercased().contains("secure") || subrole.lowercased().contains("secure") { return true }
        for label in [title, description, identifier] {
            let label = bounded(label, scalars: 512)
            let lower = label.lowercased().replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            if ["password", "passphrase", "passcode", "парол", "api key", "apikey", "access token", "secret key", "секретный ключ"].contains(where: lower.contains) {
                return true
            }
            if ConversationMemory.sanitized(label) != label { return true }
        }
        return false
    }

    static func textValue(role: String, raw: String) -> (text: String, truncated: Bool)? {
        guard ["AXTextField", "AXTextArea", "AXComboBox", "AXStaticText"].contains(role) else { return nil }
        let prefix = Array(raw.unicodeScalars.prefix(maximumValueScalars + 1))
        let text = String(String.UnicodeScalarView(prefix.prefix(maximumValueScalars)))
        guard ConversationMemory.sanitized(text) == text,
              !omitSubtree(role: role, subrole: "", protected: false, title: text) else { return nil }
        return (text, prefix.count > maximumValueScalars)
    }

    static func metadata(_ raw: String, scalars: Int) -> String {
        ConversationMemory.sanitized(bounded(raw, scalars: scalars))
    }

    static func encoded(_ source: DesktopUIInspection) throws -> String {
        var result = source
        if result.controls.count > maximumNodes {
            result.controls = Array(result.controls.prefix(maximumNodes))
            result.truncated = true
            if !result.reasons.contains("node_limit") { result.reasons.append("node_limit") }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(result)
        while data.count > maximumJSONBytes, !result.controls.isEmpty {
            result.controls.removeLast()
            result.truncated = true
            if !result.reasons.contains("json_byte_limit") { result.reasons.append("json_byte_limit") }
            data = try encoder.encode(result)
        }
        guard data.count <= maximumJSONBytes, let text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "Doppiko.UIInspection", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "The accessibility result exceeded its output budget."])
        }
        return text
    }

    /// Pass button and control semantics to the OpenAI computer model without
    /// exposing editable text values that may be outside the visible frame.
    static func modelContext(from encoded: String) -> String? {
        guard let data = encoded.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["stale"] as? Bool != true,
              var controls = root["controls"] as? [[String: Any]] else { return nil }
        controls = controls.map { source in
            var control = source
            control.removeValue(forKey: "value")
            control.removeValue(forKey: "valueTruncated")
            control.removeValue(forKey: "globalBounds")
            return control
        }
        root = [
            "appName": root["appName"] ?? "",
            "bundleID": root["bundleID"] ?? "",
            "coordinateFrame": root["coordinateFrame"] ?? [:],
            "coordinateSystem": root["coordinateSystem"] ?? "",
            "controls": controls,
            "scope": root["scope"] ?? ""
        ]
        guard let safeData = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes]),
              safeData.count <= maximumJSONBytes,
              let safeText = String(data: safeData, encoding: .utf8) else { return nil }
        return safeText
    }
}

/// Read-only native inspection: no event posting, cursor movement, screenshots,
/// permission prompts or model calls. AX IPC happens off the main actor.
@MainActor
enum DesktopUIInspector {
    static func inspect(snapshot: DesktopSnapshot? = nil) async throws -> String {
        guard AXIsProcessTrusted() else {
            throw NSError(domain: "Doppiko.UIInspection", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Accessibility access is required to read native controls."])
        }
        guard let application = NSWorkspace.shared.frontmostApplication, !application.isTerminated else {
            throw NSError(domain: "Doppiko.UIInspection", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "There is no available frontmost application."])
        }
        let pid = application.processIdentifier
        let bundleID = DesktopUIInspectionPolicy.metadata(application.bundleIdentifier ?? "", scalars: 160)
        let name = DesktopUIInspectionPolicy.metadata(application.localizedName ?? "Application", scalars: 120)
        let frame = snapshot.flatMap { DesktopUICoordinateFrame.screenshot(width: $0.width, height: $0.height, displayBounds: $0.displayBounds) } ?? .global
        let task = Task.detached(priority: .userInitiated) {
            try DesktopUIAXReader(processID: pid, bundleID: bundleID, appName: name, coordinateFrame: frame).inspect()
        }
        var result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        result.frontmostProcessIDAfter = NSWorkspace.shared.frontmostApplication?.processIdentifier
        result.stale = result.frontmostProcessIDAfter != pid
        if result.stale { result.reasons.append("frontmost_application_changed") }
        return try DesktopUIInspectionPolicy.encoded(result)
    }
}

private final class DesktopUIAXReader {
    private let deadline = ProcessInfo.processInfo.systemUptime + 1.35
    private var result: DesktopUIInspection
    private var lastReadFailed = false
    private var exhausted = false
    private var focused: AXUIElement?

    init(processID: Int32, bundleID: String, appName: String, coordinateFrame: DesktopUICoordinateFrame) {
        result = DesktopUIInspection(processID: processID, bundleID: bundleID, appName: appName)
        result.coordinateFrame = coordinateFrame
    }

    func inspect() throws -> DesktopUIInspection {
        let app = AXUIElementCreateApplication(result.processID)
        var queue: [(element: AXUIElement, parent: Int?)] = [(app, nil)]
        var cursor = 0
        var seen = Set<UInt>()
        var approximateBytes = 700
        while cursor < queue.count, cursor < DesktopUIInspectionPolicy.maximumNodes {
            try Task.checkCancellation()
            guard !exhausted, ProcessInfo.processInfo.systemUptime < deadline else { markTruncated("deadline"); break }
            let item = queue[cursor]; cursor += 1
            guard seen.insert(CFHash(item.element)).inserted else { continue }
            let role = string(item.element, kAXRoleAttribute) ?? ""
            if lastReadFailed { result.omittedProtectedSubtrees += 1; continue }
            let subrole = string(item.element, kAXSubroleAttribute) ?? ""
            if lastReadFailed { result.omittedProtectedSubtrees += 1; continue }
            let protected = value(item.element, NSAccessibility.Attribute.containsProtectedContent.rawValue) as? NSNumber
            if lastReadFailed || DesktopUIInspectionPolicy.omitSubtree(role: role, subrole: subrole, protected: protected?.boolValue ?? false) {
                result.omittedProtectedSubtrees += 1; continue
            }
            let title = string(item.element, kAXTitleAttribute)
            if lastReadFailed { result.omittedProtectedSubtrees += 1; continue }
            let description = string(item.element, kAXDescriptionAttribute)
            if lastReadFailed { result.omittedProtectedSubtrees += 1; continue }
            let identifier = string(item.element, kAXIdentifierAttribute)
            if lastReadFailed || DesktopUIInspectionPolicy.omitSubtree(role: role, subrole: subrole, protected: false,
                title: title ?? "", description: description ?? "", identifier: identifier ?? "") {
                result.omittedProtectedSubtrees += 1; continue
            }
            if item.parent == nil {
                focused = element(app, kAXFocusedUIElementAttribute)
            }
            let enabled = (value(item.element, kAXEnabledAttribute) as? NSNumber)?.boolValue
            let actions = availableActions(item.element)
            let bounds = globalBounds(item.element)
            var text: (text: String, truncated: Bool)?
            if ["AXTextField", "AXTextArea", "AXComboBox", "AXStaticText"].contains(role),
               let raw = string(item.element, kAXValueAttribute), !lastReadFailed {
                text = DesktopUIInspectionPolicy.textValue(role: role, raw: raw)
            }
            let index = result.controls.count
            result.controls.append(DesktopUIControl(index: index, parent: item.parent,
                role: DesktopUIInspectionPolicy.bounded(role, scalars: 80),
                title: title.map { DesktopUIInspectionPolicy.metadata($0, scalars: 140) },
                description: description.map { DesktopUIInspectionPolicy.metadata($0, scalars: 160) },
                identifier: identifier.map { DesktopUIInspectionPolicy.metadata($0, scalars: 140) },
                enabled: enabled, focused: focused.map { CFEqual(item.element, $0) } ?? false,
                availableActions: actions.names, actionsReadComplete: actions.complete,
                bounds: bounds.map { result.coordinateFrame.convert($0) }, globalBounds: bounds,
                value: text?.text, valueTruncated: text?.truncated ?? false))
            approximateBytes += 350 + role.utf8.count + (title.map { DesktopUIInspectionPolicy.bounded($0, scalars: 140).utf8.count } ?? 0)
                + (description.map { DesktopUIInspectionPolicy.bounded($0, scalars: 160).utf8.count } ?? 0)
                + (identifier.map { DesktopUIInspectionPolicy.bounded($0, scalars: 140).utf8.count } ?? 0)
                + (text?.text.utf8.count ?? 0) + actions.names.reduce(0) { $0 + $1.utf8.count }
            if approximateBytes >= 14_000 { markTruncated("json_byte_limit"); break }

            // Prefer the current window over menus and unrelated background
            // windows. Its own protection markers are checked on the next pass.
            if item.parent == nil, let window = element(app, kAXFocusedWindowAttribute) {
                queue.append((window, index))
            } else {
                let slots = max(0, DesktopUIInspectionPolicy.maximumNodes - queue.count)
                for child in children(item.element, maximum: slots) { queue.append((child, index)) }
            }
        }
        if cursor < queue.count { markTruncated("node_limit") }
        return result
    }

    private func markTruncated(_ reason: String) {
        result.truncated = true
        if !result.reasons.contains(reason) { result.reasons.append(reason) }
    }

    private func failure(_ attribute: String, _ error: AXError) {
        lastReadFailed = true
        let code = attribute + ":" + String(error.rawValue)
        if result.readFailures.count < 12, !result.readFailures.contains(code) { result.readFailures.append(code) }
    }

    private func ready(_ element: AXUIElement, attribute: String) -> Bool {
        lastReadFailed = false
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard !Task.isCancelled, remaining > 0 else {
            exhausted = true; lastReadFailed = true; markTruncated("deadline"); return false
        }
        let error = AXUIElementSetMessagingTimeout(element, Float(min(0.045, remaining)))
        guard error == .success else { failure(attribute, error); return false }
        return true
    }

    private func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        guard ready(element, attribute: attribute) else { return nil }
        var output: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &output)
        if [.attributeUnsupported, .noValue, .notImplemented].contains(error) { return nil }
        guard error == .success else { failure(attribute, error); return nil }
        return output
    }
    private func string(_ element: AXUIElement, _ attribute: String) -> String? { value(element, attribute) as? String }
    private func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let output = value(element, attribute), CFGetTypeID(output) == AXUIElementGetTypeID() else { return nil }
        return (output as! AXUIElement)
    }
    private func availableActions(_ element: AXUIElement) -> (names: [String], complete: Bool) {
        guard ready(element, attribute: "AXActions") else { return ([], false) }
        var output: CFArray?
        let error = AXUIElementCopyActionNames(element, &output)
        if [.actionUnsupported, .notImplemented].contains(error) { return ([], false) }
        guard error == .success else { failure("AXActions", error); return ([], false) }
        let names = output as? [String] ?? []
        let included = names.prefix(24).filter { $0.unicodeScalars.prefix(257).count <= 256 }
        let complete = included.count == names.count
        if !complete { markTruncated("action_list_limit") }
        return (Array(included), complete)
    }
    private func globalBounds(_ element: AXUIElement) -> DesktopUIBounds? {
        guard let position = value(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID() else { return nil }
        let positionValue = position as! AXValue
        guard AXValueGetType(positionValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(positionValue, .cgPoint, &point),
              let size = value(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        let sizeValue = size as! AXValue
        guard AXValueGetType(sizeValue) == .cgSize else { return nil }
        var dimensions = CGSize.zero
        guard AXValueGetValue(sizeValue, .cgSize, &dimensions), point.x.isFinite, point.y.isFinite,
              dimensions.width.isFinite, dimensions.height.isFinite, dimensions.width >= 0, dimensions.height >= 0 else { return nil }
        return DesktopUIBounds(x: point.x, y: point.y, width: dimensions.width, height: dimensions.height)
    }
    private func children(_ element: AXUIElement, maximum: Int) -> [AXUIElement] {
        guard maximum > 0 else { markTruncated("node_limit"); return [] }
        guard ready(element, attribute: kAXChildrenAttribute) else { return [] }
        var output: CFArray?
        let error = AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, maximum + 1, &output)
        if [.attributeUnsupported, .noValue, .notImplemented].contains(error) { return [] }
        guard error == .success else { failure(kAXChildrenAttribute, error); return [] }
        let elements = output as? [AXUIElement] ?? []
        if elements.count > maximum { markTruncated("node_limit") }
        return Array(elements.prefix(maximum))
    }
}
