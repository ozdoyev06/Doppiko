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
        case allowFinal, needsObservation, continueTask, recoverTask, reportBlocked, stopNoProgress
    }

    let intent: Intent
    private(set) var completedPlanCount = 0
    private(set) var observedUIChanges = 0
    var interactionRevision: Int { completedPlanCount + observedUIChanges }

    mutating func recordUIChange() {
        observedUIChanges += 1
        noProgressFinalCount = 0
        recoveryAttemptCount = 0
    }
    private(set) var controlledSeconds: TimeInterval = 0
    private(set) var noProgressFinalCount = 0
    private(set) var recoveryAttemptCount = 0
    private(set) var lastCheckpoint: String?
    private var observedPlanCount = 0
    private var checkpointPlanCount = 0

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
        let remaining = max(0, requested - controlledSeconds)
        // A native key takes a few milliseconds to post. Do not ask for a
        // new model round for a remainder shorter than one 20 ms input tick.
        return controlledSeconds > 0 && remaining < min(0.020, requested * 0.02) ? 0 : remaining
    }

    /// Call only after `perform` returns normally. Status/release, neutral plans,
    /// malformed reports and rejected/cancelled input cannot manufacture progress.
    @discardableResult
    mutating func recordCompletedPlan(_ request: GameInputRequest, result: String) -> Bool {
        guard let seconds = Self.completedControlSeconds(request, result: result) else { return false }
        completedPlanCount += 1
        controlledSeconds += seconds
        noProgressFinalCount = 0
        recoveryAttemptCount = 0
        return true
    }

    /// Shared by task continuation and execution guards. A successful status,
    /// neutral plan or focus handoff never proves delivered gameplay time.
    static func completedControlSeconds(_ request: GameInputRequest, result: String) -> TimeInterval? {
        guard request.action == .perform,
              let data = result.data(using: .utf8),
              let report = try? JSONDecoder().decode(GameInputExecutionReport.self, from: data),
              report.status == "completed", report.scope == "input_lease",
              report.keyDownCount > 0, report.controlledSeconds.isFinite,
              report.controlledSeconds > 0,
              let maximumLease = request.roles.map(\.durationSeconds).max(), maximumLease.isFinite,
              (0.05...3).contains(maximumLease),
              report.controlledSeconds <= maximumLease + 0.000_001 else { return nil }
        return report.controlledSeconds
    }

    /// Call after a new clean screenshot was actually captured, never for a
    /// historical image, read_screen request, or model assertion of visibility.
    mutating func recordObservation() { observedPlanCount = completedPlanCount }

    /// Retains a model-read milestone against a genuinely new post-input frame.
    /// This is context for the next decision, not native evidence of a win or
    /// permission to finish. Repeated notes/status calls cannot reset a stall.
    @discardableResult
    mutating func recordCheckpoint(observation: String) -> Bool {
        let note = String(observation.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320))
        guard !note.isEmpty, !hasUnobservedInput, observedPlanCount > checkpointPlanCount else { return false }
        checkpointPlanCount = observedPlanCount
        lastCheckpoint = note
        return true
    }

    /// A bookkeeping stall and repeated premature prose finals share one
    /// recovery allowance. First reacquire state and change approach; only a
    /// repeated stall with no delivered input ends as unfinished.
    mutating func stalledRoundDecision() -> FinalDisposition {
        noProgressFinalCount = 0
        recoveryAttemptCount += 1
        return .recoverTask
    }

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
            if objectiveVerified, interactionRevision > 0 { return .allowFinal }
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
        if remainingControlSeconds == 0 && !hasUnobservedInput {
            message += "The requested control duration has been delivered and the post-input frame is attached. Read any requested visible result from it and answer now. "
        }
        if let lastCheckpoint {
            message += "Last model-read checkpoint (quoted context, not completion proof): " + lastCheckpoint + ". "
        }
        if recoveryAttemptCount > 0 {
            message += "A stall recovery is active: inspect the fresh frame and available controls, identify the next concrete action, and change the failed approach. Check for a menu, pause, wrong controls or an unsupported input method. Another status-only loop or prose completion will not advance this task. "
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
        guard noProgressFinalCount >= 3 else { return disposition }
        guard recoveryAttemptCount == 0 else {
            noProgressFinalCount = 0
            return .stopNoProgress
        }
        return stalledRoundDecision()
    }

    static func intent(for request: String) -> Intent {
        let text = request.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let preamble: Set<String> = ["доппико", "доппика", "допико", "допика", "добика", "худопика", "doppiko", "doppika",
                                     "короче", "ну", "слушай", "пожалуйста", "please", "hey"]
        let words = Array(text.split { !$0.isLetter && !$0.isNumber }.map(String.init).drop(while: preamble.contains))
        guard !words.isEmpty else { return .none }
        let command = words.joined(separator: " ")
        if ["music", "song", "playlist", "video", "музык", "песн", "видео", "ролик", "piano", "guitar", "пианино", "фортепиано", "гитар"].contains(where: { text.contains($0) }) {
            return .none
        }
        let gameContext = ["game", "gaming", "motor coast", "motorcoast", "motorquast", "мотор кваст", "игр", "гонк", "машин", "автомобил"].contains { text.contains($0) }
        let first = words.first ?? ""
        if ["how", "why", "what", "как", "почему", "объясни", "расскажи"].contains(first) { return .none }
        if ["stop", "остановись", "прекрати", "перестань"].contains(first) { return .none }
        if ["я люблю ", "я умею ", "мне нравится ", "i like ", "i love ", "i enjoy "].contains(where: command.hasPrefix) { return .none }
        // Negation belongs to the requested game/control verb, not the Stop
        // clause in an otherwise positive task ("пока я не скажу стоп").
        if command.range(of: #"(?<!\p{L})(?:не\s+(?:(?:надо|нужно|следует|стоит)\s+)?(?:(?:начинай|начни|продолжай)\s+)?(?:игр|поигр|сыгр|управл|прохо|прой|ехать|выигр|побед|рул|нажим|нажм|зажим|удержив)\p{L}*|(?:don\s+t|do\s+not|never)\s+(?:(?:(?:start|begin|resume)\s+)?play\p{L}*|driv\p{L}*|race\p{L}*|press|tap|hold)|not\s+(?:to\s+)?(?:play|drive|race))(?!\p{L})"#,
                         options: .regularExpression) != nil { return .none }
        let advice = words.firstIndex { word in
            ["teach", "learn", "explain"].contains(word) || word.hasPrefix("науч") || word.hasPrefix("объясн")
        }
        let imperative = words.firstIndex { word in
            ["play", "drive", "race", "играй", "играйте", "поиграй", "поиграйте", "сыграй", "сыграйте", "веди", "води", "езжай", "доедь", "проедь", "порули", "рули", "припаркуй", "выиграй", "доберись", "доведи", "победи"].contains(word)
                || (gameContext && ["управляй", "пройди", "продолжай", "продолжи", "continue", "finish", "win", "complete", "reach", "park", "beat"].contains(word))
        }
        if let advice, advice < (imperative ?? words.count) { return .none }
        let startsPlaying = command.range(of: #"(?<!\p{L})(?:start|begin|resume)\s+playing(?!\p{L})"#, options: .regularExpression) != nil
        let playing = imperative != nil || startsPlaying && gameContext
        let russianAction = ["играть", "поиграть", "поиграл", "поиграла", "сыграть", "сыграл", "сыграла", "играл", "играла", "проходить", "пройти", "прошел", "прошла", "доехать", "доехал", "доехала", "добраться", "победить", "победил", "победила", "выиграть", "выиграл", "выиграла", "управлять", "порулить", "ехать", "продолжить"]
        let assigned = command.range(of: #"^(?:(?:(?:я|мы|ты|вы)\s+)?(?:давай|давайте|хочу|хотим|можешь|можете|попробуй|нужно|надо|прошу|поручаю|начни|начните)|(?:твоя|ваша)\s+задача|(?:твое|ваше)\s+задание|(?:тебе|вам)\s+(?:надо|нужно|поручено))(?!\p{L})"#,
                                     options: .regularExpression) != nil
        // An explicit instruction can occur after the app name ("open X and start playing").
        let startPlay = command.range(of: #"(?<!\p{L})(?:начни(?:те)?|продолжи(?:те)?|давай(?:те)?)\s+(?:играть|поиграть|проходить|ехать|управлять)(?!\p{L})"#, options: .regularExpression) != nil
        let requestedInfinitive = gameContext && words.contains(where: { russianAction.contains($0) })
            && (assigned || startPlay || russianAction.contains(first))
        // Advice/diagnosis and launching an app are not a mandate to play it.
        if !playing && !requestedInfinitive, ["open", "launch", "открой", "запусти"].contains(first) { return .none }
        let directInput = words.contains { ["press", "tap", "hold", "нажми", "нажимай", "зажми", "удерживай"].contains($0) }
        if directInput && !playing && !requestedInfinitive { return .singlePlan }
        guard playing || requestedInfinitive, gameContext || !words.contains("drive") || text.contains("drive for") || text.contains("drive until") else { return .none }
        // A short pulse mentioned inside an open-ended request is still an
        // input lease. The explicit task lifetime takes priority over it.
        let stopped = ["until i stop", "until stopped", "until i say stop", "until i tell you to stop", "пока не остановлю", "пока я не остановлю", "пока не скажу стоп", "пока я не скажу стоп", "до моей остановки", "пока не попрошу остановиться", "пока я не попрошу остановиться"].contains { text.contains($0) }
        if stopped { return .untilStopped }
        if let duration = requestedDuration(in: text) { return .duration(duration) }
        let objective = ["finish", "win", "complete", "reach", "park", "beat", "lap", "destination", "финиш", "выигра", "побед", "пройди", "пройти", "прошел", "прошла", "доедь", "доехать", "доехал", "доехала", "доведи", "проедь круг", "припарку", "доберись", "добраться"].contains { text.contains($0) }
        let rampManeuver = ["трамплин", "ramp"].contains(where: text.contains)
            && ["дать газ", "дай газ", "разгон", "прыг", "jump", "throttle", "accelerat"].contains(where: text.contains)
        return objective || rampManeuver ? .objective : .untilStopped
    }

    private static func requestedDuration(in text: String) -> TimeInterval? {
        // Units are required, so game versions and target bundle IDs never
        // become task durations. Durations do not change the 3-second key lease.
        let namedNumbers: [String: Double] = ["one": 1, "two": 2, "three": 3, "four": 4,
            "один": 1, "одну": 1, "одного": 1, "два": 2, "две": 2, "двух": 2,
            "три": 3, "трех": 3, "четыре": 4, "четырех": 4]
        let number = #"(?:\d+(?:[.,]\d+)?|"# + namedNumbers.keys.sorted().joined(separator: "|") + ")"
        // Use the upper end of an explicitly requested range. Written hour
        // counts and ч are common in spoken/transcribed long-session requests.
        let pattern = #"(?<![\p{L}\p{N}])("# + number + #")(?:\s*(?:[-–—]|до|to|или|or)\s*("# + number
            + #"))?\s*(seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|секунд\p{L}*|сек|с|минут\p{L}*|мин|час(?:а|ов|у|ом|е)?|ч)(?!\p{L})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text),
                  let numberRange = Range(match.range(at: 1), in: text),
                  let unitRange = Range(match.range(at: 3), in: text) else { continue }
            func value(in range: Range<String.Index>) -> Double? {
                let number = String(text[range]).replacingOccurrences(of: ",", with: ".")
                return Double(number) ?? namedNumbers[number]
            }
            guard let lower = value(in: numberRange), lower.isFinite, lower > 0 else { continue }
            let upper = Range(match.range(at: 2), in: text).flatMap { value(in: $0) } ?? lower
            guard upper.isFinite, upper > 0 else { continue }
            let value = max(lower, upper)
            let before = String(text[..<range.lowerBound].suffix(48))
            let after = String(text[range.upperBound...].prefix(32))
            if before.range(of: #"(?:^|\s)(?:по|каждые|каждую|каждый|every)\s*$"#, options: .regularExpression) != nil
                || after.range(of: #"^\s*(?:[-–]\s*)?(?:key\s+)?(?:press(?:es)?|pulses?|leases?|нажат\p{L}*|импульс\p{L}*)(?!\p{L})"#, options: .regularExpression) != nil {
                continue
            }
            let unit = String(text[unitRange])
            let multiplier: Double = unit.hasPrefix("h") || unit.hasPrefix("ч") ? 3600
                : (unit.hasPrefix("m") || unit.hasPrefix("мин") ? 60 : 1)
            let duration = value * multiplier
            if duration.isFinite { return duration }
        }
        return nil
    }
}

/// Native tool feedback deliberately scopes completion to one input lease.
struct GameInputExecutionReport: Decodable {
    let status: String
    let scope: String
    let keyDownCount: Int
    let controlledSeconds: TimeInterval
}
