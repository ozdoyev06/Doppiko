import Foundation

/// A provider deadline survives relaunches. Checking it happens before audio
/// recording, credential access or budget reservations, not after paid STT.
@MainActor
final class APIRateLimitGate {
    private let defaults: UserDefaults
    private static let prefix = "doppiko.apiCooldown."

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func deadline(for model: String, now: Date = Date()) -> Date? {
        let value = defaults.double(forKey: Self.prefix + model)
        guard value.isFinite, value > now.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    @discardableResult
    func record(model: String, delay: TimeInterval, now: Date = Date()) -> Date? {
        guard delay.isFinite, delay > 0 else { return deadline(for: model, now: now) }
        let candidate = now.addingTimeInterval(delay)
        guard candidate.timeIntervalSince1970.isFinite else { return deadline(for: model, now: now) }
        let until = max(deadline(for: model, now: now) ?? candidate, candidate)
        defaults.set(until.timeIntervalSince1970, forKey: Self.prefix + model)
        return until
    }

    func check(model: String, now: Date = Date()) throws {
        if let until = deadline(for: model, now: now) { throw OpenAIError.cooldown(until) }
    }
}
