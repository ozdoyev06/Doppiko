import CoreGraphics
import Foundation

/// Modifier flags belong to exactly one pointer action. No held keyboard state
/// is introduced, so cancellation or a failed drag cannot leave a key pressed.
enum PointerModifiers {
    static func parse(_ value: Any?) throws -> [String] {
        guard let value, !(value is NSNull) else { return [] }
        guard let values = value as? [String], values.count <= 4 else { throw ComputerUseError.invalidArguments }
        let aliases = ["COMMAND": "CMD", "META": "CMD", "SUPER": "CMD", "CONTROL": "CTRL", "OPTION": "ALT", "⌘": "CMD", "⌥": "ALT", "⇧": "SHIFT", "⌃": "CTRL", "CTRL_L": "CTRL", "SHIFT_L": "SHIFT", "ALT_L": "ALT", "SUPER_L": "CMD"]
        let normalized = values.map { $0.trimmingCharacters(in:.whitespacesAndNewlines).uppercased() }.map { aliases[$0] ?? $0 }
        guard normalized.allSatisfy({ ["CMD", "CTRL", "ALT", "SHIFT"].contains($0) }),
              Set(normalized).count == normalized.count else { throw ComputerUseError.unsupportedAction }
        return normalized
    }

    static func flags(_ keys: [String]) -> CGEventFlags {
        keys.reduce(into: CGEventFlags()) { flags, key in
            switch key {
            case "CMD": flags.insert(.maskCommand)
            case "CTRL": flags.insert(.maskControl)
            case "ALT": flags.insert(.maskAlternate)
            case "SHIFT": flags.insert(.maskShift)
            default: break
            }
        }
    }
}
