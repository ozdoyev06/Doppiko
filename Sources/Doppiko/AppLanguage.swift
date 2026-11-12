import Foundation

enum AppLanguage: String, Codable, CaseIterable, Identifiable {
    case english = "en"
    case russian = "ru"

    var id: String { rawValue }
    var nativeName: String { self == .english ? "English" : "Русский" }
    var shortCode: String { rawValue.uppercased() }
    var responseLanguage: String { self == .english ? "English" : "Russian" }

    func text(_ english: String, _ russian: String) -> String {
        self == .english ? english : russian
    }
}

enum MotionQuality: String, Codable, CaseIterable, Identifiable {
    case minimal
    case balanced
    case expressive

    var id: String { rawValue }
    var durationScale: Double {
        switch self { case .minimal: return 0; case .balanced: return 0.85; case .expressive: return 1 }
    }
    var showDepth: Bool { self == .expressive }
    var reducesMotion: Bool { self == .minimal }

    /// Battery saving shortens bounded transitions instead of turning the
    /// companion into an instantaneous size jump. Accessibility still wins.
    func effectiveDurationScale(reduceMotion: Bool, lowPowerMode: Bool) -> Double {
        reduceMotion || reducesMotion ? 0 : durationScale * (lowPowerMode ? 0.72 : 1)
    }

    func title(in language: AppLanguage) -> String {
        switch self {
        case .minimal: return language.text("Calm", "Спокойно")
        case .balanced: return language.text("Balanced", "Баланс")
        case .expressive: return language.text("Fluid", "Плавно")
        }
    }

    func subtitle(in language: AppLanguage) -> String {
        switch self {
        case .minimal: return language.text("Less motion", "Меньше движения")
        case .balanced: return language.text("Quiet transitions", "Мягкие переходы")
        case .expressive: return language.text("Subtle depth", "Лёгкая глубина")
        }
    }
}
