import AppKit
import ApplicationServices
import CoreFoundation
import Foundation

struct DesktopUIControl: Encodable, Sendable {
    let index: Int
    let parent: Int?
    let role: String
    let title: String?
    let description: String?
    let help: String?
    let identifier: String?
    let enabled: Bool?
    let selected: Bool?
    let expanded: Bool?
    let focused: Bool
    let availableActions: [String]
    let actionsReadComplete: Bool
    let bounds: DesktopUIBounds?
    let globalBounds: DesktopUIBounds?
    let value: String?
    let valueTruncated: Bool
    let semanticValue: String?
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

struct DesktopUITargetObservation: Equatable {
    let identity: String
    let label: String
    let state: String
    let availableActions: [String]
    let hasMeaningfulState: Bool

    var summary: String {
        [label, state, availableActions.isEmpty ? nil : "actions=\(availableActions.joined(separator: ","))"]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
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
    private static let semanticValueRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuItem", "AXMenuButton",
        "AXSwitch", "AXTab", "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXToggle"
    ]
    private static let statefulRoles: Set<String> = semanticValueRoles.union(["AXOutline", "AXTable", "AXRow"])

    static func bounded(_ value: String, scalars limit: Int) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.prefix(max(0, limit))))
    }

    static func omitSubtree(role: String, subrole: String, protected: Bool,
                            title: String = "", description: String = "", identifier: String = "", help: String = "") -> Bool {
        if protected || role.lowercased().contains("secure") || subrole.lowercased().contains("secure") { return true }
        for label in [title, description, identifier, help] {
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

    static func semanticValue(role: String, raw: Any?) -> String? {
        guard semanticValueRoles.contains(role), let raw else { return nil }
        let text: String
        if let number = raw as? NSNumber {
            text = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
        } else if let string = raw as? String {
            text = string
        } else {
            return nil
        }
        guard !text.isEmpty, ConversationMemory.sanitized(text) == text,
              !omitSubtree(role: role, subrole: "", protected: false, title: text) else { return nil }
        return bounded(text, scalars: 80)
    }

    static func shouldReadSemanticValue(role: String) -> Bool { semanticValueRoles.contains(role) }
    static func shouldReadSelectionState(role: String) -> Bool { statefulRoles.contains(role) }

    static func targetSummary(role: String, title: String?, description: String?, help: String?, identifier: String?,
                              value: String?, enabled: Bool?, selected: Bool?, expanded: Bool?, actions: [String]) -> String? {
        let metadata = [title, description, help, identifier].compactMap { $0 }.filter { !$0.isEmpty }
        guard !omitSubtree(role: role, subrole: "", protected: false,
                           title: title ?? "", description: description ?? "", identifier: identifier ?? "", help: help ?? "") else {
            return "protected target details omitted"
        }
        let label = metadata.first ?? value
        guard let label, !label.isEmpty else { return nil }
        var parts = [bounded(role, scalars: 80), "\"\(bounded(label, scalars: 100))\""]
        if let value, value != label { parts.append("value=\"\(bounded(value, scalars: 60))\"") }
        if let enabled { parts.append(enabled ? "enabled" : "disabled") }
        if let selected { parts.append(selected ? "selected" : "not-selected") }
        if let expanded { parts.append(expanded ? "expanded" : "collapsed") }
        if !actions.isEmpty { parts.append("actions=\(actions.prefix(4).joined(separator: ","))") }
        return parts.joined(separator: " · ")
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
            "scope": root["scope"] ?? "",
            "truncated": root["truncated"] ?? false,
            "truncationReasons": root["reasons"] ?? [],
            "omittedProtectedSubtrees": root["omittedProtectedSubtrees"] ?? 0,
            "readFailures": root["readFailures"] ?? []
        ]
        guard let safeData = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes]),
              safeData.count <= maximumJSONBytes,
              let safeText = String(data: safeData, encoding: .utf8) else { return nil }
        return safeText
    }

    /// Matches a screenshot-pixel point to the smallest accessible control at
    /// that point. This is read-only and uses only the already redacted model
    /// context passed to the agent.
    static func targetObservation(at point: CGPoint, from context: String?) -> DesktopUITargetObservation? {
        guard point.x.isFinite, point.y.isFinite,
              let context, let data = context.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["stale"] as? Bool != true,
              let controls = root["controls"] as? [[String: Any]] else { return nil }
        let candidates: [(area: Double, control: [String: Any])] = controls.compactMap { control in
            guard let bounds = control["bounds"] as? [String: Any],
                  let x = (bounds["x"] as? NSNumber)?.doubleValue,
                  let y = (bounds["y"] as? NSNumber)?.doubleValue,
                  let width = (bounds["width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["height"] as? NSNumber)?.doubleValue,
                  width > 0, height > 0,
                  Double(point.x) >= x, Double(point.y) >= y,
                  Double(point.x) <= x + width, Double(point.y) <= y + height else { return nil }
            return (width * height, control)
        }
        guard let control = candidates.min(by: { $0.area < $1.area })?.control else { return nil }
        return targetObservation(control: control, bundleID: root["bundleID"] as? String ?? "")
    }

    static func focusedTargetObservation(from context: String?) -> DesktopUITargetObservation? {
        guard let context, let data = context.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["stale"] as? Bool != true,
              let controls = root["controls"] as? [[String: Any]],
              let control = controls.first(where: { $0["focused"] as? Bool == true }) else { return nil }
        return targetObservation(control: control, bundleID: root["bundleID"] as? String ?? "")
    }

    private static func targetObservation(control: [String: Any], bundleID: String) -> DesktopUITargetObservation? {
        guard let role = control["role"] as? String else { return nil }
        let label = ["title", "description", "help", "identifier"].compactMap { control[$0] as? String }
            .first(where: { !$0.isEmpty }) ?? role
        let identifier = (control["identifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let controlIndex = (control["index"] as? NSNumber)?.stringValue ?? "?"
        let identityValue = identifier ?? "\(label)#\(controlIndex)"
        let state = stateFields(control, keys: ["enabled", "selected", "expanded", "semanticValue"])
        let meaningfulState = control["selected"] != nil || control["expanded"] != nil
            || (control["semanticValue"] != nil && ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXToggle"].contains(role))
        let actions = (control["availableActions"] as? [String] ?? []).prefix(6).map { bounded($0, scalars: 40) }
        return DesktopUITargetObservation(identity: "\(bundleID): \(role): \(identityValue)",
            label: "\(role) ‘\(bounded(label, scalars: 100))’", state: state, availableActions: actions,
            hasMeaningfulState: meaningfulState)
    }

    /// Summarizes only observable native-control state changes; never returns
    /// editable field contents or assumes an empty diff means no visual change.
    static func stateChangeSummary(from before: String?, to after: String?) -> String {
        guard let old = stateMap(before), let new = stateMap(after) else {
            return "No comparable native-control state was available; inspect the screenshot."
        }
        let keys = Set(old.keys).union(new.keys).sorted()
        let changes = keys.compactMap { key -> String? in
            guard old[key] != new[key] else { return nil }
            return "\(key): \(old[key] ?? "absent") → \(new[key] ?? "absent")"
        }
        if changes.isEmpty { return "No readable native-control state change; this does not rule out a visual change." }
        return "Changed: " + changes.prefix(6).joined(separator: "; ")
    }

    private static func stateMap(_ context: String?) -> [String: String]? {
        guard let context, let data = context.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["stale"] as? Bool != true,
              let controls = root["controls"] as? [[String: Any]] else { return nil }
        var result: [String: String] = [:]
        for control in controls {
            guard let role = control["role"] as? String else { continue }
            let label = ["identifier", "title", "description", "help"].compactMap { control[$0] as? String }
                .first(where: { !$0.isEmpty }) ?? ""
            let index = (control["index"] as? NSNumber)?.stringValue ?? "?"
            let identity = (control["identifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "\(label)#\(index)"
            let state = stateFields(control, keys: ["enabled", "selected", "expanded", "focused", "semanticValue"])
            guard !state.isEmpty else { continue }
            result["\(role) ‘\(bounded(identity, scalars: 100))’"] = state
        }
        return result
    }

    private static func stateFields(_ control: [String: Any], keys: [String]) -> String {
        keys.compactMap { key -> String? in
            guard let value = control[key] else { return nil }
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                return "\(key)=\(number.boolValue ? "true" : "false")"
            }
            if let string = value as? String { return "\(key)=\(bounded(string, scalars: 80))" }
            return nil
        }.joined(separator: ", ")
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

    /// Resolve the target under a native click while its cursor animation runs.
    /// The bounded query returns control semantics only, never editable values.
    static func targetDescription(at globalPoint: CGPoint) async -> String? {
        guard AXIsProcessTrusted(), globalPoint.x.isFinite, globalPoint.y.isFinite else { return nil }
        let task = Task.detached(priority: .userInitiated) {
            DesktopUITargetReader.describe(at: globalPoint)
        }
        return await task.value
    }
}

private enum DesktopUITargetReader {
    static func describe(at point: CGPoint) -> String? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.28
        let system = AXUIElementCreateSystemWide()
        guard setTimeout(system, deadline), var current = hitTest(system, point, deadline) else { return nil }
        for _ in 0..<5 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let role = string(current, kAXRoleAttribute, deadline) ?? ""
            if role.contains("Secure") { return nil }
            let protected = number(current, NSAccessibility.Attribute.containsProtectedContent.rawValue, deadline)?.boolValue ?? false
            let title = string(current, kAXTitleAttribute, deadline)
            let description = string(current, kAXDescriptionAttribute, deadline)
            let help = DesktopUIInspectionPolicy.shouldReadSelectionState(role: role)
                ? string(current, kAXHelpAttribute, deadline) : nil
            let identifier = string(current, kAXIdentifierAttribute, deadline)
            guard !DesktopUIInspectionPolicy.omitSubtree(role: role, subrole: "", protected: protected,
                title: title ?? "", description: description ?? "", identifier: identifier ?? "", help: help ?? "") else { return nil }
            let rawValue: Any? = DesktopUIInspectionPolicy.shouldReadSemanticValue(role: role)
                ? value(current, kAXValueAttribute, deadline) : nil
            let semanticValue = DesktopUIInspectionPolicy.semanticValue(role: role, raw: rawValue)
            var actions: [String] = []
            if setTimeout(current, deadline) {
                var names: CFArray?
                if AXUIElementCopyActionNames(current, &names) == .success {
                    actions = Array((names as? [String] ?? []).prefix(4))
                }
            }
            if let summary = DesktopUIInspectionPolicy.targetSummary(role: role, title: title,
                description: description, help: help, identifier: identifier, value: semanticValue,
                enabled: number(current, kAXEnabledAttribute, deadline)?.boolValue,
                selected: DesktopUIInspectionPolicy.shouldReadSelectionState(role: role)
                    ? number(current, kAXSelectedAttribute, deadline)?.boolValue : nil,
                expanded: DesktopUIInspectionPolicy.shouldReadSelectionState(role: role)
                    ? number(current, kAXExpandedAttribute, deadline)?.boolValue : nil,
                actions: actions) {
                return summary
            }
            guard let parent = element(current, kAXParentAttribute, deadline) else { return nil }
            current = parent
        }
        return nil
    }

    private static func hitTest(_ system: AXUIElement, _ point: CGPoint, _ deadline: TimeInterval) -> AXUIElement? {
        guard setTimeout(system, deadline) else { return nil }
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success else { return nil }
        return element
    }
    private static func setTimeout(_ element: AXUIElement, _ deadline: TimeInterval) -> Bool {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return false }
        return AXUIElementSetMessagingTimeout(element, Float(min(0.025, remaining))) == .success
    }
    private static func value(_ element: AXUIElement, _ key: String, _ deadline: TimeInterval) -> CFTypeRef? {
        guard setTimeout(element, deadline) else { return nil }
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success ? result : nil
    }
    private static func string(_ element: AXUIElement, _ key: String, _ deadline: TimeInterval) -> String? {
        value(element, key, deadline) as? String
    }
    private static func number(_ element: AXUIElement, _ key: String, _ deadline: TimeInterval) -> NSNumber? {
        value(element, key, deadline) as? NSNumber
    }
    private static func element(_ source: AXUIElement, _ key: String, _ deadline: TimeInterval) -> AXUIElement? {
        guard let result = value(source, key, deadline), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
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
            let help = DesktopUIInspectionPolicy.shouldReadSelectionState(role: role)
                ? string(item.element, kAXHelpAttribute) : nil
            if lastReadFailed { result.omittedProtectedSubtrees += 1; continue }
            let identifier = string(item.element, kAXIdentifierAttribute)
            if lastReadFailed || DesktopUIInspectionPolicy.omitSubtree(role: role, subrole: subrole, protected: false,
                title: title ?? "", description: description ?? "", identifier: identifier ?? "", help: help ?? "") {
                result.omittedProtectedSubtrees += 1; continue
            }
            if item.parent == nil {
                focused = element(app, kAXFocusedUIElementAttribute)
            }
            let enabled = (value(item.element, kAXEnabledAttribute) as? NSNumber)?.boolValue
            let selected = DesktopUIInspectionPolicy.shouldReadSelectionState(role: role)
                ? (value(item.element, kAXSelectedAttribute) as? NSNumber)?.boolValue : nil
            let expanded = DesktopUIInspectionPolicy.shouldReadSelectionState(role: role)
                ? (value(item.element, kAXExpandedAttribute) as? NSNumber)?.boolValue : nil
            let actions = availableActions(item.element)
            let bounds = globalBounds(item.element)
            let rawSemanticValue = DesktopUIInspectionPolicy.shouldReadSemanticValue(role: role)
                ? DesktopUIInspectionPolicy.semanticValue(role: role, raw: value(item.element, kAXValueAttribute)) : nil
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
                help: help.map { DesktopUIInspectionPolicy.metadata($0, scalars: 160) },
                identifier: identifier.map { DesktopUIInspectionPolicy.metadata($0, scalars: 140) },
                enabled: enabled, selected: selected, expanded: expanded,
                focused: focused.map { CFEqual(item.element, $0) } ?? false,
                availableActions: actions.names, actionsReadComplete: actions.complete,
                bounds: bounds.map { result.coordinateFrame.convert($0) }, globalBounds: bounds,
                value: text?.text, valueTruncated: text?.truncated ?? false, semanticValue: rawSemanticValue))
            approximateBytes += 350 + role.utf8.count + (title.map { DesktopUIInspectionPolicy.bounded($0, scalars: 140).utf8.count } ?? 0)
                + (description.map { DesktopUIInspectionPolicy.bounded($0, scalars: 160).utf8.count } ?? 0)
                + (help.map { DesktopUIInspectionPolicy.bounded($0, scalars: 160).utf8.count } ?? 0)
                + (identifier.map { DesktopUIInspectionPolicy.bounded($0, scalars: 140).utf8.count } ?? 0)
                + (text?.text.utf8.count ?? 0) + (rawSemanticValue?.utf8.count ?? 0)
                + actions.names.reduce(0) { $0 + $1.utf8.count }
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
