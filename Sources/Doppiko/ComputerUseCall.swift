import CoreFoundation
import Foundation

enum ComputerUseError: LocalizedError {
    case invalidCall, unsupportedAction, invalidArguments, invalidBounds, invalidScreenshot, invalidAcknowledgement

    var errorDescription: String? {
        switch self {
        case .invalidCall: return "The computer request is incomplete or malformed. No computer action was executed."
        case .unsupportedAction: return "The computer request contains an unsupported action or key. Request a supported compact action group."
        case .invalidArguments: return "The computer request has invalid action arguments. No action from this group was executed."
        case .invalidBounds: return "The computer coordinates do not match the current screenshot. Inspect a fresh screen before acting."
        case .invalidScreenshot: return "A current in-memory PNG or JPEG screenshot is required for the computer result."
        case .invalidAcknowledgement: return "Only the exact safety checks approved for this computer request may be acknowledged."
        }
    }
}

/// Validates the complete provider action group before the native driver sees
/// any leaf. It translates data, never executes code or grants confirmation.
/// Responses can describe one action or an ordered batch. Both use the same validation and approval path.
struct ComputerUseCall {
    let callID: String
    let rawItem: [String: Any]
    let safetyChecks: [[String: Any]]
    let nativeActions: [[String: Any]]
    let requestsScreenshot: Bool
    let hasInput: Bool
    private let points: [(Int, Int)]

    var nativeArguments: [String: Any]? {
        guard !nativeActions.isEmpty else { return nil }
        if nativeActions.count == 1 { return nativeActions[0] }
        return ["action": "batch", "actions": nativeActions]
    }

    init(item: [String: Any]) throws {
        let allowed: Set<String> = ["type", "id", "call_id", "status", "action", "actions", "pending_safety_checks"]
        guard Set(item.keys).isSubset(of: allowed), item["type"] as? String == "computer_call",
              let callID = item["call_id"] as? String, Self.identifier(callID) else {
            throw ComputerUseError.invalidCall
        }
        let single = item["action"].flatMap { $0 is NSNull ? nil : $0 }
        let batch = item["actions"].flatMap { $0 is NSNull ? nil : $0 }
        let actions: [[String: Any]]
        switch (single, batch) {
        case (let one as [String: Any], nil): actions = [one]
        case (nil, let many as [[String: Any]]) where (1...8).contains(many.count): actions = many
        case (let one as [String: Any], let many as [[String: Any]]) where many.count == 1:
            // Both wire representations may be present. Collapse only an identical single action.
            guard JSONSerialization.isValidJSONObject(one), JSONSerialization.isValidJSONObject(many[0]),
                  let lhs = try? JSONSerialization.data(withJSONObject: one, options: [.sortedKeys]),
                  let rhs = try? JSONSerialization.data(withJSONObject: many[0], options: [.sortedKeys]),
                  lhs == rhs else { throw ComputerUseError.invalidCall }
            actions = many
        default: throw ComputerUseError.invalidCall
        }
        if let status = item["status"], status as? String != "completed" { throw ComputerUseError.invalidCall }
        if let value = item["id"] {
            guard let value = value as? String, Self.identifier(value) else { throw ComputerUseError.invalidCall }
        }
        let checks: [[String: Any]]
        if let value = item["pending_safety_checks"] {
            guard let values = value as? [[String: Any]], values.count <= 16 else { throw ComputerUseError.invalidCall }
            var identifiers = Set<String>()
            for check in values {
                guard Set(check.keys).isSubset(of: ["id", "code", "message"]),
                      let id = check["id"] as? String, Self.identifier(id), identifiers.insert(id).inserted else {
                    throw ComputerUseError.invalidCall
                }
                for (key, limit) in [("code", 128), ("message", 2048)] {
                    if let value = check[key], !(value is NSNull) {
                        guard let text = value as? String, text.utf8.count <= limit,
                              !text.unicodeScalars.contains(where: { $0.value == 0 }) else { throw ComputerUseError.invalidCall }
                    }
                }
            }
            checks = values
        } else { checks = [] }

        var leaves: [[String: Any]] = []
        var coordinates: [(Int, Int)] = []
        var screenshot = false
        var input = false
        for action in actions {
            guard let type = action["type"] as? String else { throw ComputerUseError.invalidArguments }
            switch type {
            case "click", "double_click", "move":
                let required: Set<String> = ["type", "x", "y"]
                let allowed: Set<String> = type == "move" ? ["type", "x", "y", "keys"] : ["type", "x", "y", "button", "keys"]
                try Self.keys(action, required: required, allowed: allowed)
                let point = try Self.point(action); coordinates.append(point)
                var leaf: [String: Any] = ["action": type, "x": point.0, "y": point.1]
                if type != "move" {
                    let button: String
                    if let value = action["button"] {
                        guard let value = value as? String, ["left", "right", "wheel", "middle"].contains(value) else {
                            throw ComputerUseError.unsupportedAction
                        }
                        button = value == "wheel" ? "middle" : value
                    } else { button = "left" }
                    leaf["button"] = button
                    // click_method is intentionally absent, including on a
                    // double click: the native driver's existing policy wins.
                }
                let modifiers = try PointerModifiers.parse(action["keys"])
                if !modifiers.isEmpty { leaf["keys"] = modifiers }
                leaves.append(leaf); input = true
            case "scroll":
                try Self.keys(action, required: ["type", "x", "y", "scroll_x", "scroll_y"],
                              allowed: ["type", "x", "y", "scroll_x", "scroll_y", "keys"])
                let point = try Self.point(action); coordinates.append(point)
                let dx = try Self.integer(action["scroll_x"], limit: 1200, signed: true)
                let dy = try Self.integer(action["scroll_y"], limit: 1200, signed: true)
                guard dx != 0 || dy != 0 else { throw ComputerUseError.invalidArguments }
                // Both API and native leaf use positive-down deltas; the
                // native CGEvent boundary performs the required sign inversion.
                var leaf: [String: Any] = ["action": "scroll", "x": point.0, "y": point.1, "delta_x": dx, "delta_y": dy]
                let modifiers = try PointerModifiers.parse(action["keys"])
                if !modifiers.isEmpty { leaf["keys"] = modifiers }
                leaves.append(leaf)
                input = true
            case "keypress":
                try Self.keys(action, required: ["type", "keys"])
                guard let keys = action["keys"] as? [String], (1...5).contains(keys.count) else {
                    throw ComputerUseError.invalidArguments
                }
                let normalized = try Self.keypress(keys)
                guard Set(normalized).count == normalized.count,
                      normalized.contains(where: { !Self.modifiers.contains($0) }) else { throw ComputerUseError.invalidArguments }
                leaves.append(["action": "key", "keys": normalized]); input = true
            case "type":
                try Self.keys(action, required: ["type", "text"])
                guard let text = action["text"] as? String, !text.isEmpty, text.utf8.count <= 16_000,
                      text.utf16.count <= 8000, text.count <= 4000,
                      !text.unicodeScalars.contains(where: { $0.value == 0 }) else { throw ComputerUseError.invalidArguments }
                leaves.append(["action": "type", "text": text]); input = true
            case "drag":
                try Self.keys(action, required: ["type", "path"], allowed: ["type", "path", "keys"])
                guard let path = action["path"] as? [[String: Any]], (2...64).contains(path.count) else {
                    throw ComputerUseError.invalidArguments
                }
                var translated: [[String: Any]] = []
                for element in path {
                    try Self.keys(element, required: ["x", "y"])
                    let point = try Self.point(element); coordinates.append(point)
                    translated.append(["x": point.0, "y": point.1])
                }
                var leaf: [String: Any] = ["action": "drag", "path": translated]
                let modifiers = try PointerModifiers.parse(action["keys"])
                if !modifiers.isEmpty { leaf["keys"] = modifiers }
                leaves.append(leaf); input = true
            case "wait":
                try Self.keys(action, required: ["type"])
                leaves.append(["action": "wait"]) // Fixed 0.5 s in the native driver.
            case "screenshot":
                try Self.keys(action, required: ["type"])
                screenshot = true
            default: throw ComputerUseError.unsupportedAction
            }
        }
        self.callID = callID; rawItem = item; safetyChecks = checks
        nativeActions = leaves; requestsScreenshot = screenshot; hasInput = input; points = coordinates
    }

    func validateBounds(width: Int, height: Int) throws {
        guard !points.isEmpty else { return }
        guard width > 0, height > 0,
              points.allSatisfy({ $0.0 < width && $0.1 < height }) else { throw ComputerUseError.invalidBounds }
    }

    /// Acknowledgement data must be the exact pending checks shown to and
    /// approved by the user. This helper never approves a check on its own.
    func makeOutput(screenshotDataURL: String, acknowledgedSafetyChecks: [[String: Any]] = []) throws -> [String: Any] {
        let prefixes = ["data:image/png;base64,", "data:image/jpeg;base64,"]
        guard screenshotDataURL.utf8.count <= 16_000_000,
              let prefix = prefixes.first(where: screenshotDataURL.hasPrefix),
              let bytes = Data(base64Encoded: String(screenshotDataURL.dropFirst(prefix.count))), !bytes.isEmpty else {
            throw ComputerUseError.invalidScreenshot
        }
        let pending = Dictionary(uniqueKeysWithValues: safetyChecks.map { ($0["id"] as! String, $0) })
        var seen = Set<String>()
        for check in acknowledgedSafetyChecks {
            guard let id = check["id"] as? String, seen.insert(id).inserted,
                  let original = pending[id], NSDictionary(dictionary: original).isEqual(to: check) else {
                throw ComputerUseError.invalidAcknowledgement
            }
        }
        var result: [String: Any] = ["type": "computer_call_output", "call_id": callID,
            "output": ["type": "computer_screenshot", "image_url": screenshotDataURL, "detail": "original"]]
        if !acknowledgedSafetyChecks.isEmpty { result["acknowledged_safety_checks"] = acknowledgedSafetyChecks }
        return result
    }

    private static func keys(_ value: [String: Any], required: Set<String>, allowed: Set<String>? = nil) throws {
        let keys = Set(value.keys)
        guard required.isSubset(of: keys), keys.isSubset(of: allowed ?? required) else { throw ComputerUseError.invalidArguments }
    }
    private static func integer(_ value: Any?, limit: Int, signed: Bool = false) throws -> Int {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite, value.doubleValue.rounded() == value.doubleValue,
              value.doubleValue >= (signed ? -Double(limit) : 0), value.doubleValue <= Double(limit) else {
            throw ComputerUseError.invalidArguments
        }
        return value.intValue
    }
    private static func point(_ value: [String: Any]) throws -> (Int, Int) {
        (try integer(value["x"], limit: 1_000_000), try integer(value["y"], limit: 1_000_000))
    }
    private static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256
            && !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
    }
    private static let modifiers: Set<String> = ["CMD", "CTRL", "ALT", "SHIFT"]
    private static func keypress(_ values: [String]) throws -> [String] {
        // Accept the common single-string spelling only when it describes one unambiguous chord.
        // A literal plus in the standard array form remains a key of its own.
        guard values.count == 1, let chord = values.first, chord != "+", chord.contains("+") else {
            return try values.map(key)
        }
        let parts = chord.components(separatedBy: "+")
        guard (2...5).contains(parts.count), parts.allSatisfy({ !$0.isEmpty }) else { throw ComputerUseError.invalidArguments }
        let keys = try parts.map(key)
        guard keys.dropLast().allSatisfy(modifiers.contains), let last = keys.last, !modifiers.contains(last) else {
            throw ComputerUseError.invalidArguments
        }
        return keys
    }
    private static func key(_ value: String) throws -> String {
        if value == " " { return "SPACE" }
        guard !value.isEmpty, value.utf8.count <= 32 else { throw ComputerUseError.unsupportedAction }
        let upper = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let aliases: [String: String] = ["⌘":"CMD","⌥":"ALT","⇧":"SHIFT","⌃":"CTRL","CTRL_L":"CTRL","SHIFT_L":"SHIFT","ALT_L":"ALT","SUPER_L":"CMD","KPENTER":"ENTER","COMMAND": "CMD", "META": "CMD", "SUPER": "CMD", "OS": "CMD", "WIN": "CMD",
            "CONTROL": "CTRL", "OPTION": "ALT", "RETURN": "ENTER", "ESCAPE": "ESC", "SPACEBAR": "SPACE",
            "ARROWLEFT": "LEFT", "ARROWRIGHT": "RIGHT", "ARROWUP": "UP", "ARROWDOWN": "DOWN",
            "PAGE_UP": "PAGEUP", "PAGE_DOWN": "PAGEDOWN", "DEL": "DELETE", "NUMPADENTER": "NUMPAD_ENTER"]
        let key = aliases[upper] ?? upper
        if modifiers.contains(key) { return key }
        let literals: Set<String> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789=[]-;'\\,./`+*×÷".map(String.init))
        let named: Set<String> = ["ENTER", "TAB", "SPACE", "BACKSPACE", "ESC", "HOME", "PAGEUP", "DELETE", "END", "PAGEDOWN",
            "LEFT", "RIGHT", "UP", "DOWN", "PLUS", "MULTIPLY", "DIVIDE", "MINUS", "EQUALS", "KP_ENTER", "NUMPAD_ENTER"]
        guard literals.contains(key) || named.contains(key) || (1...12).contains(where: { key == "F\($0)" }) else {
            throw ComputerUseError.unsupportedAction
        }
        return key
    }
}
