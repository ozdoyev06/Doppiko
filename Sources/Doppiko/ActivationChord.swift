import CoreGraphics
import Foundation

/// Modifier-only voice gestures shared by the GUI and permission-free helper.
/// Ordinary key presses are never recorded or replayed.
enum ActivationChord: String, Codable, CaseIterable, Identifiable {
    case controlOption
    case controlShift
    case optionShift

    static let storageKey = "doppiko.activationChord"
    static let changedNotification = Notification.Name("app.doppiko.activationChord.changed")
    static let applicationDomain = "app.doppiko.desktop"
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .controlOption: return "Control + Option"
        case .controlShift: return "Control + Shift"
        case .optionShift: return "Option + Shift"
        }
    }
    var modifiers: CGEventFlags {
        switch self {
        case .controlOption: return [.maskControl, .maskAlternate]
        case .controlShift: return [.maskControl, .maskShift]
        case .optionShift: return [.maskAlternate, .maskShift]
        }
    }
    func isHeld(in flags: CGEventFlags) -> Bool { flags.intersection(modifiers) == modifiers }
    static func read(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .controlOption
    }
    /// Helpers have their own bundle domain, so read the GUI's domain explicitly.
    static func readApplicationPreference() -> Self {
        let domain = applicationDomain as CFString
        CFPreferencesAppSynchronize(domain)
        let value = CFPreferencesCopyAppValue(storageKey as CFString, domain) as? String
        return value.flatMap(Self.init(rawValue:)) ?? .controlOption
    }
    static func anyModifierHeld(in flags: CGEventFlags) -> Bool {
        !flags.intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand]).isEmpty
    }
}
