import Foundation

/// A short keyboard lease is not the lifetime of the user's game task.
/// This policy consumes native execution reports and *post-action* observations;
/// neither successful key delivery nor a model's final prose proves a game goal.
struct GameTaskContinuationPolicy {
    enum Intent: Equatable {
        case none, singlePlan, objective, untilStopped
        case duration(TimeInterval)
    }
    enum FinalDisposition: Equatable {
        case allowFinal, needsObservation, continueTask, reportBlocked, stopNoProgress
    }

    let intent: Intent
    private(set) var completedPlanCount = 0
    private(set) var controlledSeconds: TimeInterval = 0
    private(set) var noProgressFinalCount = 0
    private var observedPlanCount = 0

    init(userRequest: String) { intent = Self.intent(for: userRequest) }

    var requiresContinuation: Bool {
        switch intent {
        case .objective, .untilStopped, .duration: return true
        case .none, .singlePlan: return false
        }
    }
    var hasUnobservedInput: Bool { observedPlanCount < completedPlanCount }
    var remainingControlSeconds: TimeInterval? {
        guard case .duration(let requested) = intent else { return nil }
        return max(0, requested - controlledSeconds)
    }

    /// Call only after `perform` returns normally. Status/release, neutral plans,
    /// malformed reports and rejected/cancelled input cannot manufacture progress.
    @discardableResult
    mutating func recordCompletedPlan(_ request: GameInputRequest, result: String) -> Bool {
        guard request.action == .perform,
              let data = result.data(using: .utf8),
              let report = try? JSONDecoder().decode(GameInputExecutionReport.self, from: data),
              report.status == "completed", report.scope == "input_lease",
              report.keyDownCount > 0, report.controlledSeconds.isFinite,
              report.controlledSeconds > 0 else { return false }
        completedPlanCount += 1
        controlledSeconds += report.controlledSeconds
        noProgressFinalCount = 0
        return true
    }

    /// Call after a new clean screenshot was actually captured, never for a
    /// historical image, read_screen request, or model assertion of visibility.
    mutating func recordObservation() { observedPlanCount = completedPlanCount }

    /// `objectiveVerified` must come from an explicit checkpoint with observed
    /// evidence in a current frame. A frame existing alone is not that evidence.
    mutating func terminalDecision(objectiveVerified: Bool = false, blocked: Bool = false) -> FinalDisposition {
        if blocked { return .reportBlocked }
        if hasUnobservedInput { return rejectFinal(.needsObservation) }
        switch intent {
        case .none, .singlePlan: return .allowFinal
        case .duration:
            if remainingControlSeconds == 0 { return .allowFinal }
        case .objective:
            if objectiveVerified { return .allowFinal }
        case .untilStopped: break
        }
        return rejectFinal(.continueTask)
    }

    var continuationHint: String {
        var message = "The original game task is still active. A completed 0.05–3 second input lease only confirms key delivery and release, never completion of the game task. "
        if hasUnobservedInput {
            message += "Read a fresh game frame before further input or a final answer. "
        }
        if let remaining = remainingControlSeconds {
            message += String(format: "Native control so far: %.2f seconds; requested control remaining: %.2f seconds. Model/network waiting time does not count as gameplay. ", controlledSeconds, remaining)
        }
        if intent == .untilStopped {
            message += "Keep playing in short observed plans until the user stops or a real blocker occurs. "
        } else {
            message += "Continue toward the user's original objective; mark completion only with current observed evidence. "
        }
        return message + "Adapt controls to actual frames. If progress is impossible, record the specific observed blocker rather than claim success. Never fight user input, focus loss, Stop, or the request budget."
    }

    private mutating func rejectFinal(_ disposition: FinalDisposition) -> FinalDisposition {
        noProgressFinalCount += 1
        return noProgressFinalCount >= 3 ? .stopNoProgress : disposition
    }

    static func intent(for request: String) -> Intent {
        let text = request.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "ё", with: "е")
        let words = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !words.isEmpty else { return .none }
        if ["music", "song", "playlist", "video", "музык", "песн", "видео", "ролик", "piano", "guitar", "пианино", "фортепиано", "гитар"].contains(where: { text.contains($0) }) {
            return .none
        }
        let gameContext = ["game", "gaming", "motor coast", "игр", "гонк", "машин", "автомобил"].contains { text.contains($0) }
        let playing = words.contains { word in
            ["play", "drive", "race", "играй", "играйте", "поиграй", "поиграйте", "сыграй", "сыграйте", "веди", "води", "езжай", "доедь", "проедь", "порули", "рули", "припаркуй", "выиграй"].contains(word)
                || (gameContext && ["управляй", "пройди", "продолжай", "continue", "finish", "win", "complete", "reach", "park"].contains(word))
        }
        let requestedInfinitive = gameContext && words.contains(where: { ["играть", "поиграть", "сыграть"].contains($0) })
            && ["давай", "хочу", "можешь", "можете", "попробуй", "играть", "поиграть", "сыграть"].contains(words.first ?? "")
            && !words.contains(where: { $0.hasPrefix("науч") || $0.hasPrefix("объясн") })
        // Advice/diagnosis and launching an app are not a mandate to play it.
        let first = words.first ?? ""
        if ["how", "why", "what", "как", "почему", "объясни", "расскажи"].contains(first) { return .none }
        if !playing && !requestedInfinitive, ["open", "launch", "открой", "запусти"].contains(first) { return .none }
        let directInput = words.contains { ["press", "tap", "hold", "нажми", "нажимай", "зажми", "удерживай"].contains($0) }
        if directInput && !playing { return .singlePlan }
        guard playing || requestedInfinitive, gameContext || !words.contains("drive") || text.contains("drive for") || text.contains("drive until") else { return .none }
        if let duration = requestedDuration(in: text) { return .duration(duration) }
        let stopped = ["until i stop", "until stopped", "until i say stop", "until i tell you to stop", "пока не остановлю", "пока я не остановлю", "пока не скажу стоп", "пока я не скажу стоп", "до моей остановки"].contains { text.contains($0) }
        if stopped { return .untilStopped }
        let objective = ["finish", "win", "complete", "reach", "park", "lap", "destination", "финиш", "выигра", "побед", "пройди", "доедь", "проедь круг", "припарку", "доберись"].contains { text.contains($0) }
        return objective ? .objective : .untilStopped
    }

    private static func requestedDuration(in text: String) -> TimeInterval? {
        // Units are required, so game versions and target bundle IDs never
        // become task durations. Durations do not change the 3-second key lease.
        let pattern = #"(?<![\p{L}\p{N}])(\d+(?:[.,]\d+)?)\s*(seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|секунд\p{L}*|сек|с|минут\p{L}*|мин|час\p{L}*)(?!\p{L})"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numberRange = Range(match.range(at: 1), in: text),
              let unitRange = Range(match.range(at: 2), in: text),
              let value = Double(text[numberRange].replacingOccurrences(of: ",", with: ".")),
              value.isFinite, value > 0 else { return nil }
        let unit = String(text[unitRange])
        let multiplier: Double = unit.hasPrefix("h") || unit.hasPrefix("час") ? 3600
            : (unit.hasPrefix("m") || unit.hasPrefix("мин") ? 60 : 1)
        let duration = value * multiplier
        return duration.isFinite ? duration : nil
    }
}

/// Native tool feedback deliberately scopes completion to one input lease.
struct GameInputExecutionReport: Decodable {
    let status: String
    let scope: String
    let keyDownCount: Int
    let controlledSeconds: TimeInterval
}
