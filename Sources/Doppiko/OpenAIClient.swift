import Foundation
import Combine
import Security
import CryptoKit
import ImageIO

enum OpenAIModels {
    // Explicit user selection. Auxiliary audio/routing models keep their own
    // economy contracts; errors never silently change the assistant model.
    static let assistant = "gpt-6-luna"
    static let displayName = "GPT-6 Luna"
    static let routing = "gpt-6-luna" // Optional Decisions supports Luna only.
    static let transcription = transcriptionModel(on: Date())
    static let speech = speechModel(on: Date())
    static let realtimeSpeech = "gpt-realtime-2.1-mini"
    static let legacySpeech = "gpt-4o-mini-tts-2025-12-15"

    static func assistantModel(on _: Date) -> String { assistant }
    static func transcriptionModel(on date: Date) -> String {
        date < cutoff(2027, 2, 26) ? "gpt-4o-mini-transcribe-2025-12-15" : "gpt-transcribe"
    }
    static func speechModel(on date: Date) -> String {
        date < cutoff(2027, 1, 6) ? legacySpeech : realtimeSpeech
    }
    static func reasoningEffort(_ requested: String, model: String = assistant, tools: [[String: Any]] = []) -> String {
        if model.hasPrefix("gpt-5-nano") {
            // The presence of web search rejects minimal, even if no search is
            // eventually executed. Resolve compatibility before reserving/sending.
            let offersSearch = tools.contains { ["web_search", "web_search_preview"].contains($0["type"] as? String ?? "") }
            return requested == "low" || offersSearch ? "low" : "minimal"
        }
        let supported: Set<String> = model == assistant || model == routing
            ? ["none", "low", "medium", "high", "xhigh", "max"]
            : model.hasPrefix("gpt-6") ? ["low", "medium", "high", "xhigh", "max"] : ["none", "low"]
        return supported.contains(requested) ? requested : "low"
    }
    private static func cutoff(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }
}

struct AIModelRates {
    let input: Double
    let cachedInput: Double
    let cacheWrite: Double
    let output: Double
    static func standard(for model: String) -> AIModelRates {
        if model.hasPrefix("gpt-5-nano") {
            return AIModelRates(input: 0.05, cachedInput: 0.005, cacheWrite: 0.05, output: 0.40)
        }
        if model == OpenAIModels.routing {
            return AIModelRates(input: 0.10, cachedInput: 0.01, cacheWrite: 0.125, output: 0.50)
        }
        if model == "gpt-6-luna" {
            return AIModelRates(input: 0.10, cachedInput: 0.01, cacheWrite: 0.125, output: 0.50)
        }
        // Terra Standard pricing; retain it for historical Terra records.
        return AIModelRates(input: 1, cachedInput: 0.05, cacheWrite: 1.25, output: 5)
    }
}

// No API credentials or recordings are persisted by this transport. The key is
// supplied at request time from the system Keychain, never a project file.
enum KeychainStore {
    static let service = "app.doppiko.desktop"
    static let account = "openai-api-key"

    static func containsKey() -> Bool {
        var value: CFTypeRef?
        let query: [String:Any] = [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service, kSecAttrAccount as String:account, kSecReturnAttributes as String:true, kSecMatchLimit as String:kSecMatchLimitOne, kSecUseAuthenticationUI as String:kSecUseAuthenticationUIFail]
        let status = SecItemCopyMatching(query as CFDictionary,&value)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    static func read() -> String? {
        var result: CFTypeRef?
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("sk-"), value.count > 20, !value.contains(where: \.isWhitespace) else {
            throw OpenAIError.invalidKey
        }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        let update = [kSecValueData as String: Data(value.utf8)]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = Data(value.utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let inserted = SecItemAdd(add as CFDictionary, nil)
            guard inserted == errSecSuccess else { throw OpenAIError.keychain(inserted) }
        } else if status != errSecSuccess { throw OpenAIError.keychain(status) }
    }

    static func delete() throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw OpenAIError.keychain(status) }
    }
}

enum OpenAIError: LocalizedError {
    case missingKey, invalidKey, keychain(OSStatus), invalidResponse, voiceUnavailable, timeout
    case responseOutputLimit, responseIncomplete, responseFiltered, responseFailed
    case invalidToolArguments(AICommandIssue), commandRepairExhausted(AICommandIssue)
    case budget(String), service(Int, String), inputLimit, cooldown(Date)
    var errorDescription: String? {
        switch self {
        case .missingKey: return "Добавьте OpenAI API key в настройках."
        case .invalidKey: return "Проверьте формат API key."
        case .keychain: return "Не удалось открыть системный Keychain. Разрешите Doppiko доступ к ключу."
        case .budget(let message): return message
        case .invalidResponse: return "OpenAI вернул ответ в неподдерживаемом формате. Уточните запрос."
        case .responseOutputLimit: return "Ответ OpenAI достиг лимита длины. Незавершённые команды не выполнены. Уже выполненные шаги сохранены; продолжите задачу меньшими шагами."
        case .responseIncomplete: return "OpenAI не завершил ответ. Команды этого ответа не выполнены. Уточните следующий короткий шаг."
        case .responseFiltered: return "OpenAI остановил формирование ответа фильтром. Переформулируйте запрос."
        case .responseFailed: return "OpenAI не завершил обработку запроса. Команды этого ответа не выполнены. Попробуйте позже."
        case .invalidToolArguments(let issue): return issue.message.ru
        case .commandRepairExhausted(let issue): return issue.message.ru + AICommandIssue.exhausted.ru
        case .voiceUnavailable: return "Озвучка OpenAI не завершилась. Текст ответа сохранён."
        case .timeout: return "OpenAI не ответил вовремя. Запрос остановлен."
        case .inputLimit: return "Слишком большой запрос. Сократите текст или запись."
        case .cooldown(let until):
            let seconds = max(1, Int(min(2_147_483_647, ceil(max(0, until.timeIntervalSinceNow)))))
            return "OpenAI временно ограничил запросы. Доступно через \(seconds / 60):\(String(format: "%02d", seconds % 60)). Запрос не отправлен."
        case .service(let code, let detail):
            switch code {
            case 401: return "OpenAI отклонил API key. Проверьте его в настройках."
            case 403: return "У этого API key нет доступа к выбранной модели OpenAI."
            case 404: return "Выбранная модель или API недоступны для этого проекта OpenAI."
            case 429:
                if detail.hasPrefix("insufficient_quota") { return "OpenAI сообщает об исчерпанной квоте проекта. Проверьте billing и лимит проекта." }
                if detail.hasPrefix("rate_limit_exceeded") || detail.hasPrefix("slow_down") {
                    let wait = detail.split(separator: ":").last.flatMap { Double($0) }
                    return "OpenAI временно ограничил частоту запросов." + (wait.map { " Повторите через \(String(format: "%.0f", ceil($0))) сек." } ?? " Повторите немного позже.")
                }
                return "OpenAI отклонил запрос с ограничением 429. Причина сохранена в диагностике; баланс не подтверждён."
            default: return "Ошибка OpenAI (\(code)). \(detail)"
            }
        }
    }
}

struct AIUsage {
    var inputTokens = 0
    var outputTokens = 0
    var cachedInputTokens = 0
    var cacheWriteTokens = 0
    let model: String
    var estimatedCost: Double {
        let rates = AIModelRates.standard(for: model)
        let cached = min(inputTokens, cachedInputTokens)
        let writes = min(max(0, inputTokens - cached), cacheWriteTokens)
        let uncached = max(0, inputTokens - cached - writes)
        return (Double(uncached) * rates.input + Double(cached) * rates.cachedInput
            + Double(writes) * rates.cacheWrite + Double(outputTokens) * rates.output) / 1_000_000
    }
    init(json: [String: Any] = [:], model: String = OpenAIModels.assistant) {
        self.model = model
        inputTokens = (json["input_tokens"] as? NSNumber)?.intValue ?? 0
        outputTokens = (json["output_tokens"] as? NSNumber)?.intValue ?? 0
        let details = json["input_tokens_details"] as? [String: Any] ?? [:]
        cachedInputTokens = (details["cached_tokens"] as? NSNumber)?.intValue ?? 0
        cacheWriteTokens = (details["cache_write_tokens"] as? NSNumber)?.intValue ?? 0
    }
}

struct AIToolCall {
    let name: String
    let arguments: [String: Any]
    let callID: String
    var computer: ComputerUseCall?
    var call_id: String { callID }
}

struct AIReply {
    let text: String
    let calls: [AIToolCall]
    let responseID: String?
    let usage: AIUsage
    let citations: [AICitation]
    let searchCallCount: Int
    /// Opaque provider items required when store=false computer turns continue.
    /// They remain in the current operation, never public text or diagnostics.
    let continuationItems: [[String: Any]]
    init(text: String, calls: [AIToolCall], responseID: String?, usage: AIUsage,
         citations: [AICitation] = [], searchCallCount: Int = 0,
         continuationItems: [[String: Any]] = []) {
        self.text = text; self.calls = calls; self.responseID = responseID; self.usage = usage
        self.citations = citations; self.searchCallCount = searchCallCount
        self.continuationItems = continuationItems
    }
}

/// Provider content is deliberately excluded from persistent diagnostics.
/// Invalid JSON is only called truncated when the provider also reports its
/// output-token limit; malformed completed calls are a separate failure.
struct AIResponseMetadata {
    let status: String
    let incompleteReason: String
    let outputTypes: [String]
    let inputTokens: Int
    let outputTokens: Int
    let reasoningTokens: Int
    let invalidToolJSON: Bool
    let truncatedToolJSON: Bool

    init(json: [String: Any]) {
        let statuses: Set<String> = ["completed", "incomplete", "failed", "cancelled", "queued", "in_progress"]
        let rawStatus = json["status"] as? String ?? ""
        status = statuses.contains(rawStatus) ? rawStatus : "unknown"
        let rawReason = (json["incomplete_details"] as? [String: Any])?["reason"] as? String ?? ""
        incompleteReason = ["max_output_tokens", "content_filter", "steered"].contains(rawReason) ? rawReason : (rawReason.isEmpty ? "none" : "unknown")
        let items = json["output"] as? [[String: Any]] ?? []
        let types: Set<String> = ["message", "function_call", "reasoning", "computer_call", "web_search_call", "image_generation_call", "code_interpreter_call"]
        outputTypes = items.prefix(32).map { item in
            let type = item["type"] as? String ?? ""
            return types.contains(type) ? type : "other"
        }
        let usage = json["usage"] as? [String: Any] ?? [:]
        inputTokens = max(0, (usage["input_tokens"] as? NSNumber)?.intValue ?? 0)
        outputTokens = max(0, (usage["output_tokens"] as? NSNumber)?.intValue ?? 0)
        reasoningTokens = max(0, ((usage["output_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? NSNumber)?.intValue ?? 0)
        invalidToolJSON = items.contains { item in
            guard item["type"] as? String == "function_call" else { return false }
            return AIResponseDecoder.functionArguments(item["arguments"]) == nil
        }
        truncatedToolJSON = status == "incomplete" && incompleteReason == "max_output_tokens" && invalidToolJSON
    }

    var diagnosticValues: [String: Any] {
        ["status": status, "incompleteReason": incompleteReason, "outputTypes": outputTypes,
         "inputTokens": inputTokens, "outputTokens": outputTokens, "reasoningTokens": reasoningTokens,
         "invalidToolJSON": invalidToolJSON, "truncatedToolJSON": truncatedToolJSON]
    }
}

enum AIResponseDecoder {
    /// An unambiguous object or an extra JSON string layer can be normalized locally.
    /// The continuation always uses the Responses wire format: a JSON-encoded object string.
    static func functionArguments(_ raw: Any?) -> (object: [String: Any], wire: String)? {
        if let object = raw as? [String: Any], JSONSerialization.isValidJSONObject(object),
           let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            return (object, String(decoding: data, as: UTF8.self))
        }
        guard var wire = raw as? String else { return nil }
        for _ in 0..<2 {
            guard let value = try? JSONSerialization.jsonObject(with: Data(wire.utf8), options: [.fragmentsAllowed]) else { return nil }
            if let object = value as? [String: Any] { return (object, wire) }
            guard let nested = value as? String else { return nil }
            wire = nested
        }
        return nil
    }

    /// Decode atomically. Even a valid earlier call must not escape if a later
    /// call or response is incomplete; no partial command is ever executable.
    static func decode(_ json: [String: Any], offeredTools: [[String: Any]]? = nil, computerFrame: (width: Int, height: Int)? = nil) throws -> AIReply {
        let metadata = AIResponseMetadata(json: json)
        switch metadata.status {
        case "completed": break
        case "incomplete":
            if metadata.incompleteReason == "max_output_tokens" { throw OpenAIError.responseOutputLimit }
            if metadata.incompleteReason == "content_filter" { throw OpenAIError.responseFiltered }
            throw OpenAIError.responseIncomplete
        case "failed", "cancelled": throw OpenAIError.responseFailed
        case "queued", "in_progress": throw OpenAIError.responseIncomplete
        default: throw OpenAIError.invalidResponse
        }
        guard let output = json["output"] as? [[String: Any]] else { throw OpenAIError.invalidResponse }
        var text: [String] = []
        var calls: [AIToolCall] = []
        var continuation: [[String: Any]] = []
        var citations: [AICitation] = []
        var callIDs = Set<String>()
        for item in output {
            let type = item["type"] as? String
            if ["message", "function_call", "computer_call"].contains(type ?? ""),
               let itemStatus = item["status"] as? String, itemStatus != "completed" {
                throw OpenAIError.responseIncomplete
            }
            if type == "message", item["phase"] as? String != "commentary" {
                for part in item["content"] as? [[String: Any]] ?? [] {
                    if part["type"] as? String == "output_text", let value = part["text"] as? String {
                        let offset = text.reduce(0) { $0 + $1.unicodeScalars.count + 1 }
                        for annotation in (part["annotations"] as? [[String: Any]] ?? []).prefix(64)
                            where annotation["type"] as? String == "url_citation" {
                            guard let url = annotation["url"] as? String else { continue }
                            let start = (annotation["start_index"] as? NSNumber)?.intValue ?? -1
                            let end = (annotation["end_index"] as? NSNumber)?.intValue ?? -1
                            let validRange = start >= 0 && end >= start && end <= value.unicodeScalars.count
                            let citation = AICitation(url: url,
                                title: String((annotation["title"] as? String ?? "Source").prefix(300)),
                                startIndex: validRange ? start + offset : -1,
                                endIndex: validRange ? end + offset : -1)
                            if citation.validatedURL != nil { citations.append(citation) }
                        }
                        text.append(value)
                    }
                    if part["type"] as? String == "refusal", let value = part["refusal"] as? String { text.append(value) }
                }
            }
            if type == "function_call" {
                guard let name = item["name"] as? String, !name.isEmpty,
                      let callID = item["call_id"] as? String, !callID.isEmpty,
                      callIDs.insert(callID).inserted else { throw OpenAIError.invalidToolArguments(.identity) }
                guard let arguments = functionArguments(item["arguments"]) else {
                    throw OpenAIError.invalidToolArguments(.functionArguments)
                }
                // Built-in computer calls carry safety checks in their own envelope.
                guard name != "computer" else { throw OpenAIError.invalidToolArguments(.computerEnvelope) }
                calls.append(AIToolCall(name: name, arguments: arguments.object, callID: callID))
                var wireItem = item
                wireItem["arguments"] = arguments.wire
                continuation.append(wireItem)
            }
            if type == "computer_call" {
                guard item["status"] as? String == "completed" else { throw OpenAIError.responseIncomplete }
                let computer: ComputerUseCall
                do {
                    computer = try ComputerUseCall(item: item)
                    if let size = computerFrame { try computer.validateBounds(width: size.width, height: size.height) }
                } catch ComputerUseError.invalidCall { throw OpenAIError.invalidToolArguments(.computerEnvelope) }
                catch ComputerUseError.unsupportedAction { throw OpenAIError.invalidToolArguments(.unsupportedInput) }
                catch ComputerUseError.invalidBounds { throw OpenAIError.invalidToolArguments(.screenCoordinates) }
                catch { throw OpenAIError.invalidToolArguments(.computerArguments) }
                if let offeredTools, !offeredTools.contains(where: { $0["type"] as? String == "computer" }) {
                    throw OpenAIError.invalidToolArguments(.unavailableTool)
                }
                guard callIDs.insert(computer.callID).inserted else { throw OpenAIError.invalidToolArguments(.identity) }
                calls.append(AIToolCall(name: "computer", arguments: item, callID: computer.callID, computer: computer))
                continuation.append(item)
            }
            if type == "reasoning" { continuation.append(item) }
        }
        if calls.count > 1, calls.contains(where: { $0.computer != nil }) { throw OpenAIError.invalidToolArguments(.mixedCalls) }
        guard !text.isEmpty || !calls.isEmpty else { throw OpenAIError.invalidResponse }
        return AIReply(text: text.joined(separator: "\n"), calls: calls, responseID: json["id"] as? String,
                       usage: AIUsage(json: json["usage"] as? [String: Any] ?? [:]), citations: citations,
                       searchCallCount: AIWebSearchPricing.counts(in: json).search,
                       continuationItems: continuation)
    }
}

/// Decodes the documented file-transcription SSE contract. A partial transcript
/// is preview text only; callers must wait for transcript.text.done to act.
struct TranscriptByteLineFramer {
    private var pending = Data()
    private var previousWasCR = false

    mutating func consume(byte: UInt8) throws -> String? {
        if byte == 10 && previousWasCR { previousWasCR = false; return nil }
        previousWasCR = byte == 13
        if byte == 10 || byte == 13 { return try finishLine() }
        guard pending.count < 64_000 else { throw OpenAIError.inputLimit }
        pending.append(byte)
        return nil
    }

    mutating func flush() throws -> String? {
        guard !pending.isEmpty else { return nil }
        return try finishLine()
    }

    private mutating func finishLine() throws -> String {
        guard let line = String(data:pending,encoding:.utf8) else { throw OpenAIError.invalidResponse }
        pending.removeAll(keepingCapacity:true)
        return line
    }
}

struct TranscriptStreamAccumulator {
    private var dataLines: [String] = []
    private var eventBytes = 0
    private(set) var text = ""
    private(set) var complete = false
    private(set) var eventCount = 0

    mutating func consume(line incoming: String) throws -> String? {
        let line = incoming.hasSuffix("\r") ? String(incoming.dropLast()) : incoming
        if line.hasPrefix("data:") {
            let value = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            eventBytes += value.utf8.count
            guard eventBytes <= 64_000 else { throw OpenAIError.inputLimit }
            dataLines.append(value)
            return nil
        }
        if line.isEmpty { return try flush() }
        return nil
    }

    mutating func flush() throws -> String? {
        guard !dataLines.isEmpty else { return nil }
        let payload = dataLines.joined(separator: "\n")
        dataLines.removeAll(keepingCapacity: true)
        eventBytes = 0
        guard payload != "[DONE]" else { return nil }
        guard let data = payload.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any] else { throw OpenAIError.invalidResponse }
        eventCount += 1
        switch event["type"] as? String {
        case "transcript.text.delta":
            guard let delta = event["delta"] as? String, text.utf8.count + delta.utf8.count <= 64_000 else { throw OpenAIError.invalidResponse }
            text += delta
            return text
        case "transcript.text.done":
            guard let final = event["text"] as? String, final.utf8.count <= 64_000 else { throw OpenAIError.invalidResponse }
            text = final; complete = true
            return text
        case "error": throw OpenAIError.invalidResponse
        default: return nil
        }
    }
}

/// A local conservative spending guard, not an OpenAI account balance. Budget
/// reservations are persisted before sending so crashes/cancellations cannot
/// erase potential spending. Successful calls reconcile against reported usage.
@MainActor
final class BudgetLedger: ObservableObject {
    static let shared = BudgetLedger()
    @Published private(set) var estimatedSpent: Double
    @Published private(set) var dailySpent: Double
    @Published private(set) var taskSpent: Double = 0
    @Published var spendingLimitsEnabled: Bool { didSet { defaults.set(spendingLimitsEnabled, forKey: "doppiko.budget.limitsEnabled") } }
    @Published var totalLimit: Double { didSet { persistLimits() } }
    @Published var taskLimit: Double { didSet { persistLimits() } }
    /// Optional cap for explicitly bounded diagnostics. Ordinary user tasks
    /// use the overall remaining budget instead of a hidden five-cent stop.
    @Published var taskLimitEnabled: Bool { didSet { persistLimits() } }
    private let taskCeiling: Double?
    private let defaults: UserDefaults
    private var day: String
    private var taskID = UUID()
    private var reservations: [UUID: Reservation] = [:]
    struct Reservation { let id: UUID; let amount: Double; let day: String; let taskID: UUID }

    init(defaults: UserDefaults = .standard, taskCeiling: Double? = nil) {
        self.taskCeiling = taskCeiling
        self.defaults = defaults
        let savedTotal = defaults.double(forKey: "doppiko.budget.total")
        estimatedSpent = savedTotal.isFinite ? max(0, savedTotal) : 0
        day = Self.dayKey()
        dailySpent = defaults.string(forKey: "doppiko.budget.day") == day
            ? max(0, defaults.double(forKey: "doppiko.budget.daily")) : 0
        func limit(_ key: String, _ fallback: Double) -> Double {
            guard defaults.object(forKey: key) != nil else { return fallback }
            let value = defaults.double(forKey: key)
            return value.isFinite ? min(10, max(0, value)) : fallback
        }
        spendingLimitsEnabled = defaults.object(forKey: "doppiko.budget.limitsEnabled") as? Bool ?? true
        totalLimit = limit("doppiko.budget.totalLimit", 9)
        // Daily spending is informational. Old app versions stored a daily
        // cap; that setting must never block speech or model requests again.
        defaults.removeObject(forKey: "doppiko.budget.dailyLimit")
        taskLimit = limit("doppiko.budget.taskLimit", 0.05)
        taskLimitEnabled = defaults.object(forKey: "doppiko.budget.taskLimitEnabled") as? Bool ?? false
    }
    var remaining: Double { spendingLimitsEnabled ? max(0, totalLimit - estimatedSpent) : .infinity }
    private var effectiveTaskLimit: Double? {
        guard spendingLimitsEnabled else { return taskCeiling }
        guard let taskCeiling else { return taskLimitEnabled ? taskLimit : nil }
        return taskLimitEnabled ? min(taskLimit, taskCeiling) : taskCeiling
    }
    var taskRemaining: Double { effectiveTaskLimit.map { min(remaining, max(0, $0 - taskSpent)) } ?? remaining }
    var limit: Double { get { totalLimit } set { totalLimit = newValue } }
    func beginTask() { rollover(); taskID = UUID(); taskSpent = 0 }

    func reserve(_ amount: Double) throws -> Reservation {
        ResponseTransportTrace.note("budget.reserve.enter")
        rollover()
        ResponseTransportTrace.note("budget.rollover.ready")
        guard amount.isFinite, amount >= 0 else { throw OpenAIError.inputLimit }
        let limits = (spendingLimitsEnabled ? [totalLimit] : []) + (effectiveTaskLimit.map { [$0] } ?? [])
        guard limits.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 10 }) else { throw OpenAIError.budget("Лимиты должны быть от $0 до $10. Проверьте настройки расходов.") }
        guard !spendingLimitsEnabled || estimatedSpent + amount <= totalLimit + 0.0000001 else { throw OpenAIError.budget("Достигнут общий лимит расходов Doppiko. Проверьте бюджет в настройках.") }
        if let effectiveTaskLimit {
            guard taskSpent + amount <= effectiveTaskLimit + 0.0000001 else { throw OpenAIError.budget("Достигнут явно включённый лимит этой задачи.") }
        }
        let r = Reservation(id: UUID(), amount: amount, day: day, taskID: taskID)
        reservations[r.id] = r
        ResponseTransportTrace.note("budget.before.publish")
        estimatedSpent += amount; dailySpent += amount; taskSpent += amount
        ResponseTransportTrace.note("budget.before.persist")
        persist()
        ResponseTransportTrace.note("budget.reserve.ready")
        return r
    }
    func settle(_ r: Reservation, actual: Double) {
        guard reservations.removeValue(forKey: r.id) != nil, actual.isFinite, actual >= 0 else { return }
        rollover()
        let difference = actual - r.amount
        estimatedSpent = max(0, estimatedSpent + difference)
        if day == r.day { dailySpent = max(0, dailySpent + difference) }
        if taskID == r.taskID { taskSpent = max(0, taskSpent + difference) }
        persist()
    }
    private func rollover() {
        let today = Self.dayKey()
        if today != day { day = today; dailySpent = 0; persist() }
    }
    private static func dayKey() -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }
    private func persist() {
        defaults.set(estimatedSpent, forKey: "doppiko.budget.total")
        defaults.set(dailySpent, forKey: "doppiko.budget.daily")
        defaults.set(day, forKey: "doppiko.budget.day")
    }
    private func persistLimits() {
        defaults.set(totalLimit.isFinite ? min(10, max(0, totalLimit)) : 9, forKey: "doppiko.budget.totalLimit")
        defaults.set(taskLimit.isFinite ? min(10, max(0, taskLimit)) : 0.05, forKey: "doppiko.budget.taskLimit")
        defaults.set(taskLimitEnabled, forKey: "doppiko.budget.taskLimitEnabled")
    }
}

/// The output-only speech connection is injectable so lifecycle checks never
/// need a microphone, an API key, or a paid generation.
protocol SpeechSocket: AnyObject, Sendable {
    var isRunning: Bool { get }
    var pingInFlight: Bool { get }
    func resume()
    func close()
    func receive() async throws -> URLSessionWebSocketTask.Message
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func ping() async throws
}

extension SpeechSocket { var pingInFlight: Bool { false } }

/// CFNetwork can complete a ping more than once while a socket is closing.
/// All mutable state is protected by this lock; no continuation is resumed
/// under the lock or retained after completion. Keep checked continuations.
final class SpeechPingOperation: @unchecked Sendable {
    private enum State {
        case idle
        case waiting(CheckedContinuation<Void, Error>)
        case completed(Result<Void, Error>)
    }
    private let lock = NSLock()
    private var state = State.idle

    func wait(start: @escaping @Sendable (@escaping @Sendable (Error?) -> Void) -> Void,
              onCancel: @escaping @Sendable () -> Void = {}) async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if install(continuation) {
                    start(completionHandler())
                }
            }
        }, onCancel: {
            self.cancel()
            onCancel()
        })
    }

    /// Latches cancellation even when close races continuation installation.
    func cancel() { finish(.failure(CancellationError())) }

    /// This bridge is created in a non-actor type and has an explicitly
    /// Sendable signature. CFNetwork may invoke it on any callback queue.
    private func completionHandler() -> @Sendable (Error?) -> Void {
        { [self] error in
            if let error { finish(.failure(error)) }
            else { finish(.success(())) }
        }
    }

    private func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        var immediate: Result<Void, Error>?
        var previous: CheckedContinuation<Void, Error>?
        let shouldStart = lock.withLock {
            switch state {
            case .idle:
                state = .waiting(continuation)
                return true
            case .completed(let result):
                immediate = result
                return false
            case .waiting(let existing):
                // A mistakenly reused operation must fail both waiters instead
                // of replacing and silently leaking the first continuation.
                let failure: Result<Void, Error> = .failure(CancellationError())
                state = .completed(failure)
                previous = existing
                immediate = failure
                return false
            }
        }
        if let immediate {
            previous?.resume(with: immediate)
            continuation.resume(with: immediate)
        }
        return shouldStart
    }

    private func finish(_ result: Result<Void, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            switch state {
            case .completed: return nil
            case .idle: state = .completed(result); return nil
            case .waiting(let continuation): state = .completed(result); return continuation
            }
        }
        continuation?.resume(with: result)
    }
}

private final class URLSessionSpeechSocket: SpeechSocket, @unchecked Sendable {
    let task: URLSessionWebSocketTask
    private let lifecycleLock = NSLock()
    private var closed = false
    private var pendingPings: [UUID: SpeechPingOperation] = [:]
    private var startedPings: Set<UUID> = []
    init(_ task: URLSessionWebSocketTask) { self.task = task }
    var isRunning: Bool { lifecycleLock.withLock { !closed } && task.state == .running }
    var pingInFlight: Bool { lifecycleLock.withLock { !startedPings.isEmpty } }
    func resume() { if lifecycleLock.withLock({ !closed }) { task.resume() } }
    func close() {
        let pending = lifecycleLock.withLock { () -> [SpeechPingOperation]? in
            guard !closed else { return nil }
            closed = true
            let pending = Array(pendingPings.values)
            pendingPings.removeAll()
            startedPings.removeAll()
            return pending
        }
        guard let pending else { return }
        pending.forEach { $0.cancel() }
        task.cancel(with: .goingAway, reason: nil)
    }
    func receive() async throws -> URLSessionWebSocketTask.Message { try await task.receive() }
    func send(_ message: URLSessionWebSocketTask.Message) async throws { try await task.send(message) }
    func ping() async throws {
        let id = UUID()
        let operation = SpeechPingOperation()
        let accepted = lifecycleLock.withLock {
            guard !closed else { return false }
            pendingPings[id] = operation
            return true
        }
        guard accepted else { throw CancellationError() }
        defer {
            lifecycleLock.withLock {
                _ = pendingPings.removeValue(forKey: id)
                _ = startedPings.remove(id)
            }
        }
        try await operation.wait(start: { callback in
            self.task.sendPing(pongReceiveHandler: callback)
            self.lifecycleLock.withLock {
                if self.pendingPings[id] != nil { self.startedPings.insert(id) }
            }
        }, onCancel: { self.close() })
    }
}

struct SpeechPreparationPolicy {
    var lifetime: TimeInterval = 25
    var handshakeTimeout: TimeInterval = 6
    var healthFreshness: TimeInterval = 8
    var pingTimeout: TimeInterval = 1.25
}

@MainActor
final class OpenAIClient {
    var onStatus: ((String) -> Void)?
    var onCooldown: ((Date?) -> Void)?
    nonisolated static let model = OpenAIModels.assistant
    static let routingModel = OpenAIModels.routing
    static let transcriptionModel = OpenAIModels.transcription
    static let voiceModel = OpenAIModels.speech
    private static let speechInstructions = StableSpeechContract.instructions
    private let ledger: BudgetLedger
    private let keyProvider: () -> String?
    private let injectedSession: URLSession?
    private var ownedSession: URLSession?
    private var session: URLSession {
        if let injectedSession { return injectedSession }
        if let ownedSession { return ownedSession }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 1800
        config.httpCookieStorage = nil; config.urlCache = nil
        let created = URLSession(configuration: config)
        ownedSession = created
        return created
    }
    private let rateLimitGate: APIRateLimitGate
    var modelCooldownUntil: Date? { rateLimitGate.deadline(for: Self.model) }
    // Compatibility for older callers; this always refers to the main model.
    var lunaCooldownUntil: Date? { modelCooldownUntil }
    var transcriptionCooldownUntil: Date? { rateLimitGate.deadline(for: Self.transcriptionModel) }
    private var routeCache: [String: String] = [:]
    private var routeOrder: [String] = []
    private var speechCache: [String: Data] = [:]
    private var speechOrder: [String] = []
    private var contextTokenEstimate: [String: Int] = [:]
    private let speechTransport: SpeechTransport
    private let speechSocketFactory: ((URLRequest) -> any SpeechSocket)?
    private let speechPreparationPolicy: SpeechPreparationPolicy
    private var preparedSpeech: PreparedSpeechConnection?
    private var transcriptionDiagnosticID = UUID()
    var isSpeechPrepared: Bool {
        guard let prepared = preparedSpeech else { return false }
        return !prepared.checking && prepared.lastVerifiedAt != nil && prepared.socket.isRunning
            && ProcessInfo.processInfo.systemUptime - prepared.startedAt < speechPreparationPolicy.lifetime
    }
    var isSpeechPreparationChecking: Bool { preparedSpeech?.checking ?? false }
    var isSpeechPreparationPinging: Bool { preparedSpeech?.socket.pingInFlight ?? false }

    private final class PreparedSpeechConnection {
        let socket: any SpeechSocket
        let startedAt = ProcessInfo.processInfo.systemUptime
        var lastVerifiedAt: TimeInterval?
        var checking = true
        var handedOff = false
        var readiness: Task<Bool, Never>?
        var expiry: Task<Void, Never>?
        init(socket: any SpeechSocket) { self.socket = socket }
        func close() { readiness?.cancel(); expiry?.cancel(); socket.close() }
        deinit { if !handedOff { socket.close() } }
    }

    init(ledger: BudgetLedger? = nil, rateLimitGate: APIRateLimitGate? = nil,
         keyProvider: @escaping () -> String? = KeychainStore.read,
         speechTransport: SpeechTransport? = nil,
         speechSocketFactory: ((URLRequest) -> any SpeechSocket)? = nil,
         speechPreparationPolicy: SpeechPreparationPolicy = .init(), session: URLSession? = nil) {
        self.ledger = ledger ?? .shared; self.keyProvider = keyProvider
        self.rateLimitGate = rateLimitGate ?? APIRateLimitGate()
        self.speechTransport = speechTransport ?? (Self.voiceModel == OpenAIModels.realtimeSpeech ? .realtime : .speechAPI)
        self.speechSocketFactory = speechSocketFactory
        self.speechPreparationPolicy = speechPreparationPolicy
        // Offline models never allocate network sessions. Injected test or
        // configured sessions remain owned by their caller.
        self.injectedSession = session
    }

    deinit { ownedSession?.invalidateAndCancel() }

    func respondForAction(input: [[String: Any]], tools: [[String: Any]], instructions: String,
                          computerFrame: (width: Int, height: Int)?) async throws -> AIReply {
        ResponseTransportTrace.note("action.client.enter")
        return try await respond(input: input, tools: tools, instructions: instructions,
                                 reasoningEffort: "low", maxOutputTokens: 4096, responseTimeout: 40,
                                 computerFrame: computerFrame)
    }

    func respond(input: [[String: Any]], previousResponseID: String? = nil,
                 tools: [[String: Any]] = [], instructions: String? = nil,
                 reasoningEffort: String = "none", maxOutputTokens: Int? = nil,
                 requiredTool: String? = nil,
                 responseTimeout: TimeInterval = 300, computerFrame: (width: Int, height: Int)? = nil,
                 onDiscardedCommand: (@MainActor () -> Void)? = nil,
                 previewCanvas: (@MainActor ([CanvasShape]) -> Void)? = nil,
                 onTextDelta: (@MainActor (String) -> Void)? = nil,
                 onPublicSpeech: (@MainActor (AISpeechTextUpdate) -> Void)? = nil) async throws -> AIReply {
        ResponseTransportTrace.note("respond.enter")
        guard responseTimeout.isFinite, (10...300).contains(responseTimeout) else { throw OpenAIError.inputLimit }
        let streaming = previewCanvas != nil || onTextDelta != nil || onPublicSpeech != nil
        var nextLimit = maxOutputTokens
        var nextInstructions = instructions
        var recoveryAttempts = 0
        var commandRepair: AICommandIssue?
        var nextTools = tools
        var totalUsage = AIUsage(model: Self.model)
        while true {
            let prepared = try prepareResponse(input: input, previousResponseID: previousResponseID, tools: nextTools,
                                               instructions: nextInstructions, reasoningEffort: reasoningEffort,
                                               maxOutputTokens: nextLimit, requiredTool: requiredTool, streaming: streaming)
            let json: [String: Any]
            if streaming {
                json = try await postResponseStream(payload: prepared.payload, key: prepared.key, reservation: prepared.reservation,
                                                    previewCanvas: previewCanvas, onTextDelta: onTextDelta, onPublicSpeech: onPublicSpeech, responseTimeout: responseTimeout)
            } else {
                json = try await postJSON("responses", payload: prepared.payload, key: prepared.key, reservation: prepared.reservation, responseTimeout: responseTimeout)
            }
            let usage = AIUsage(json: json["usage"] as? [String: Any] ?? [:], model: Self.model)
            let searches = AIWebSearchPricing.counts(in: json)
            let searchCost = Double(searches.search + searches.uncertain) * AIWebSearchPricing.searchCallUSD
            // Incomplete generations are billable too. Settle this attempt
            // before independently reserving any larger recovery request.
            ledger.settle(prepared.reservation, actual: usage.inputTokens > 0 || usage.outputTokens > 0 ? usage.estimatedCost + searchCost : prepared.reservation.amount)
            totalUsage.inputTokens += usage.inputTokens
            totalUsage.outputTokens += usage.outputTokens
            totalUsage.cachedInputTokens += usage.cachedInputTokens
            totalUsage.cacheWriteTokens += usage.cacheWriteTokens
            var metadata = AIResponseMetadata(json: json).diagnosticValues
            metadata["maxOutputTokens"] = prepared.outputLimit
            metadata["outputRecoveryAttempts"] = recoveryAttempts
            metadata["commandRepairAttempts"] = commandRepair == nil ? 0 : 1
            if let commandRepair { metadata["previousCommandIssue"] = commandRepair.rawValue }
            metadata["totalInputTokens"] = totalUsage.inputTokens
            metadata["totalOutputTokens"] = totalUsage.outputTokens
            metadata["time"] = Date().timeIntervalSince1970
            UserDefaults.standard.set(metadata, forKey: "doppiko.lastResponseMetadata")
            try Task.checkCancellation()
            if commandRepair == nil, let recoveredLimit = AIOutputRecoveryPolicy.recoveryLimit(response: json, tools: nextTools,
                    currentLimit: prepared.outputLimit, recoveryAttempts: recoveryAttempts) {
                recoveryAttempts += 1
                nextLimit = recoveredLimit
                nextInstructions = [instructions, AIOutputRecoveryPolicy.retryInstructions].compactMap { $0 }.joined(separator: "\n\n")
                onTextDelta?("")
                onStatus?("Ответ не поместился · повторяю с полными командами меньшими шагами")
                try Task.checkCancellation()
                continue
            }
            let reply: AIReply
            do {
                reply = try AIResponseDecoder.decode(json, offeredTools: nextTools, computerFrame: computerFrame)
                if commandRepair != nil {
                    let availableNames = Set(nextTools.compactMap { $0["type"] as? String == "function" ? $0["name"] as? String : nil })
                    guard reply.calls.allSatisfy({ $0.computer != nil || $0.name == "request_confirmation" || availableNames.contains($0.name) }) else {
                        throw OpenAIError.invalidToolArguments(.unavailableTool)
                    }
                    let completedIDs = Set(input.compactMap { item -> String? in
                        guard ["function_call_output", "computer_call_output"].contains(item["type"] as? String ?? "") else { return nil }
                        return item["call_id"] as? String
                    })
                    if reply.calls.contains(where: { completedIDs.contains($0.callID) }) { throw OpenAIError.invalidToolArguments(.identity) }
                }
            }
            catch OpenAIError.invalidToolArguments(let issue) {
                let localTools = AICommandIssue.repairTools(response: json, offered: nextTools)
                let canRepair = commandRepair == nil && recoveryAttempts == 0 && localTools != nil
                let result = canRepair ? "requested" : (commandRepair == nil ? "stopped" : "exhausted")
                let record: [String: Any] = ["issue": issue.rawValue, "state": result, "time": Date().timeIntervalSince1970]
                UserDefaults.standard.set(record, forKey: "doppiko.lastCommandRejection")
                metadata["commandIssue"] = issue.rawValue
                UserDefaults.standard.set(metadata, forKey: "doppiko.lastResponseMetadata")
                onTextDelta?("")
                onDiscardedCommand?()
                try Task.checkCancellation()
                guard canRepair, let localTools else {
                    if commandRepair != nil { throw OpenAIError.commandRepairExhausted(issue) }
                    throw OpenAIError.invalidToolArguments(issue)
                }
                commandRepair = issue
                nextTools = localTools
                let retry = "Replan only the current unexecuted step from the same input and last confirmed results. No command from the rejected reply ran. Keep earlier completed work and approvals. " + issue.correction + " Return one valid next command toward the original goal, or explain a genuine blocker. Do not repeat commentary or claim success."
                nextInstructions = [instructions, retry].compactMap { $0 }.joined(separator: "\n\n")
                onStatus?("Исправляю команду")
                try Task.checkCancellation()
                continue
            }
            if let commandRepair {
                UserDefaults.standard.set(["issue": commandRepair.rawValue, "state": "recovered", "time": Date().timeIntervalSince1970] as [String: Any], forKey: "doppiko.lastCommandRejection")
            }
            onTextDelta?(reply.text)
            if let id = json["id"] as? String {
                // Only the completed generation belongs to this response ID;
                // the discarded attempt is usage, not conversation context.
                contextTokenEstimate[id] = usage.inputTokens > 0 ? usage.inputTokens + usage.outputTokens
                    : prepared.context + prepared.estimatedTokens + prepared.outputLimit
                if contextTokenEstimate.count > 40 { contextTokenEstimate = [id: contextTokenEstimate[id]!] }
            }
            return AIReply(text: reply.text, calls: reply.calls, responseID: reply.responseID,
                           usage: totalUsage, citations: reply.citations, searchCallCount: reply.searchCallCount,
                           continuationItems: reply.continuationItems)
        }
    }

    private struct PreparedResponse {
        let payload: [String: Any]
        let key: String
        let reservation: BudgetLedger.Reservation
        let context: Int
        let estimatedTokens: Int
        let outputLimit: Int
    }

    /// All heterogeneous input inspection, payload construction and budget
    /// reservation complete synchronously before the first transport suspension.
    /// The async response frame retains one prepared value rather than recursive
    /// actor-inherited closures and an in-progress Any-heavy dictionary literal.
    @MainActor
    private func prepareResponse(input: [[String: Any]], previousResponseID: String?, tools: [[String: Any]],
                                 instructions: String?, reasoningEffort: String, maxOutputTokens: Int?,
                                 requiredTool: String?, streaming: Bool) throws -> PreparedResponse {
        try Task.checkCancellation()
        if let requiredTool {
            let offered = requiredTool == "computer" && tools.contains(where: { $0["type"] as? String == "computer" })
                || tools.contains(where: { $0["type"] as? String == "function" && $0["name"] as? String == requiredTool })
            guard offered else {
                throw OpenAIError.inputLimit
            }
        }
        try rateLimitGate.check(model: Self.model)
        let key = try apiKey()
        ResponseTransportTrace.note("respond.key.ready")
        let input = tools.contains(where: { $0["type"] as? String == "computer" })
            ? try ComputerInputImagePolicy.normalized(input) : input
        let estimates = Self.inputEstimate(input)
        ResponseTransportTrace.note("respond.input.estimated")
        guard estimates.images <= 8, estimates.tokens <= 90_000 else { throw OpenAIError.inputLimit }
        let context: Int
        if let previousResponseID { context = contextTokenEstimate[previousResponseID] ?? 0 }
        else { context = 0 }
        guard context + estimates.tokens < 180_000 else { throw OpenAIError.inputLimit }
        // Reserve without assuming a cache hit. Reconcile from server usage.
        let outputLimit = Self.outputTokenLimit(reasoningEffort: reasoningEffort, maxOutputTokens: maxOutputTokens, tools: tools)
        ResponseTransportTrace.note("respond.output.limit.ready")
        let reservation = try ledger.reserve(Self.reservationEstimate(estimatedInputTokens: context + estimates.tokens,
                                                                     tools: tools, instructions: instructions ?? "", reasoningEffort: reasoningEffort,
                                                                     maxOutputTokens: outputLimit))
        ResponseTransportTrace.note("respond.reservation.ready")
        var payload: [String: Any] = ["model": Self.model, "input": Self.compatibleInput(input, model: Self.model), "max_output_tokens": outputLimit,
            "reasoning": ["effort": OpenAIModels.reasoningEffort(reasoningEffort, tools: tools)],
            "prompt_cache_key": "doppiko-economy-native-v1", "service_tier": "default", "store": false]
        if Self.model.hasPrefix("gpt-5-nano") { payload["text"] = ["verbosity": "low"] }
        if let previousResponseID { payload["previous_response_id"] = previousResponseID }
        if !tools.isEmpty { payload["tools"] = tools; payload["parallel_tool_calls"] = false }
        if let requiredTool {
            payload["tool_choice"] = requiredTool == "computer" && tools.contains(where: { $0["type"] as? String == "computer" })
                ? ["type": "computer"] : ["type": "function", "name": requiredTool]
        }
        for tool in tools where tool["type"] as? String != "function" {
            payload["max_tool_calls"] = 1
            break
        }
        var include: [String] = []
        if AIWebSearchPricing.isEnabled(in: tools) { include.append("web_search_call.action.sources") }
        if tools.contains(where: { $0["type"] as? String == "computer" }) { include.append("reasoning.encrypted_content") }
        if !include.isEmpty { payload["include"] = include }
        if let instructions, !instructions.isEmpty { payload["instructions"] = instructions }
        if streaming { payload["stream"] = true }
        ResponseTransportTrace.note("respond.payload.ready")
        return PreparedResponse(payload: payload, key: key, reservation: reservation, context: context,
                                estimatedTokens: estimates.tokens, outputLimit: outputLimit)
    }

    /// Legacy Nano accepts auto/high/low image detail, not original. Keep
    /// the actual pixels, dimensions and tool arguments unchanged.
    nonisolated static func compatibleInput(_ input: [[String: Any]], model: String) -> [[String: Any]] {
        guard model.hasPrefix("gpt-5-nano") else { return input }
        return input.map { original in
            var message = original
            if var parts = message["content"] as? [[String: Any]] {
                for index in parts.indices where parts[index]["type"] as? String == "input_image"
                    && parts[index]["detail"] as? String == "original" {
                    parts[index]["detail"] = "auto"
                }
                message["content"] = parts
            }
            return message
        }
    }

    func route(text: String) async throws -> String {
        let phrase = String(text.prefix(4000))
        if let cached = routeCache[phrase] { return cached }
        try rateLimitGate.check(model: Self.routingModel)
        let key = try apiKey()
        let reserve = max(0.0001, Double(phrase.utf8.count + 1600) * AIModelRates.standard(for: Self.routingModel).cacheWrite / 1_000_000)
        let reservation = try ledger.reserve(reserve)
        let choices: [[String: String]] = [
            ["value": "chat", "description": "Conversation or question answerable without the user's screen."],
            ["value": "screen", "description": "Explain, read, identify or discuss something visible on screen or under the pointer, without changing apps."],
            ["value": "act", "description": "Perform a task by clicking, typing, scrolling or using shortcuts on the user's Mac."],
            ["value": "draw", "description": "Show, highlight, circle, point at or annotate a visible screen item. Draw a guide overlay."]]
        let payload: [String: Any] = ["model": Self.routingModel, "input": phrase,
            "prompt_cache_key": "doppiko-route-v1",
            "questions": [["type": "choice", "name": "intent", "instructions": "Choose the user's immediate intent. Screen references include 'this', 'here', 'look', 'смотри', 'вот', 'иконка' when they refer to the screen. A request to change or operate an application is act, a visual explanation is screen, and an annotation is draw.", "choices": choices]]]
        let json = try await postJSON("decisions", payload: payload, key: key, reservation: reservation)
        var usage = AIUsage(json: json["usage"] as? [String: Any] ?? [:], model: Self.routingModel); usage.outputTokens = 0
        ledger.settle(reservation, actual: usage.inputTokens > 0 ? usage.estimatedCost : reserve)
        guard let answers = json["answers"] as? [[String: Any]], let value = answers.first?["choice"] as? String,
              choices.contains(where: { $0["value"] == value }) else { throw OpenAIError.invalidResponse }
        routeCache[phrase] = value; routeOrder.append(phrase)
        if routeOrder.count > 128 { routeCache.removeValue(forKey: routeOrder.removeFirst()) }
        return value
    }

    func transcribe(data: Data, fileName: String = "utterance.wav", durationSeconds: Double = 60,
                    context: TranscriptionContext = TranscriptionContext(),
                    onTranscript: (@MainActor (String) -> Void)? = nil) async throws -> String {
        let diagnosticID = UUID()
        transcriptionDiagnosticID = diagnosticID
        let useStream = onTranscript != nil
        var diagnostic: [String: Any] = ["time": Date().timeIntervalSince1970, "phase": "starting", "attempt": 1,
            "httpstatus": 0, "contentType": useStream ? "text/event-stream" : "application/json",
            "lines": 0, "events": 0, "complete": false, "errorCode": 0, "audioBytes": data.count,
            "durationSeconds": durationSeconds.isFinite ? durationSeconds : -1]
        @MainActor func updateDiagnostic(_ values: [String: Any]) {
            diagnostic.merge(values) { _, new in new }
            if transcriptionDiagnosticID == diagnosticID { UserDefaults.standard.set(diagnostic, forKey: "doppiko.lastSTTStream") }
        }
        updateDiagnostic([:])
        do {
            try Task.checkCancellation()
            try rateLimitGate.check(model: Self.transcriptionModel)
            // A held recording may exceed a minute. Bound bytes and reserve
            // its actual duration against the existing budget, rather than
            // rejecting a valid compressed file at an arbitrary time cutoff.
            guard !data.isEmpty, data.count <= 8_000_000, durationSeconds.isFinite, durationSeconds >= 0 else { throw OpenAIError.inputLimit }
            let key = try apiKey()
            let perMinute = Self.transcriptionModel.hasPrefix("gpt-4o-mini-transcribe") ? 0.003 : 0.0045
            let cost = max(0.000075, durationSeconds / 60 * perMinute)
            let reservation = try ledger.reserve(cost)
            let boundary = "Doppiko-\(UUID().uuidString)"
            var body = Data()
            func field(_ name: String, _ value: String) {
                body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            field("model", Self.transcriptionModel)
            if useStream { field("stream", "true") }
            if Self.transcriptionModel.hasPrefix("gpt-4o-mini-transcribe") {
                field("response_format", "json")
                if context.expectedLanguages.count == 1 { field("language", context.expectedLanguages[0]) }
                let hints = (["Doppiko, Доппико. Preserve the speaker’s language and literal words."] + context.keywords).joined(separator: " ")
                field("prompt", hints)
            } else {
                for language in context.expectedLanguages { field("languages[]", language) }
                for term in context.keywords { field("keywords[]", term) }
            }
            let safeName = fileName.hasSuffix(".m4a") ? "utterance.m4a" : "utterance.wav"
            let mime = safeName.hasSuffix(".m4a") ? "audio/mp4" : "audio/wav"
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\nContent-Type: \(mime)\r\n\r\n".utf8))
            body.append(data); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            var riskReservation: BudgetLedger.Reservation?
            var retrySendAttempted = false
            defer { if let riskReservation, !retrySendAttempted { ledger.settle(riskReservation, actual: 0) } }
            for attempt in 0...1 {
                do {
                    try Task.checkCancellation()
                    updateDiagnostic(["phase": "connecting", "attempt": attempt + 1, "httpstatus": 0, "lines": 0, "events": 0, "complete": false, "errorCode": 0])
                    if riskReservation != nil { retrySendAttempted = true }
                    let text: String
                    if useStream, let onTranscript {
                        text = try await streamTranscription(body: body, boundary: boundary, key: key, reservation: reservation,
                                                             onTranscript: onTranscript, onDiagnostic: updateDiagnostic)
                    } else {
                        let result = try await postData("audio/transcriptions", body: body, contentType: "multipart/form-data; boundary=\(boundary)",
                            key: key, reservation: reservation, model: Self.transcriptionModel, retryRateLimit: false, onHTTPResponse: { http in
                                updateDiagnostic(["phase": "reading", "httpstatus": http.statusCode, "contentType": "application/json"])
                            })
                        guard let json = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any],
                              let final = json["text"] as? String else { throw OpenAIError.invalidResponse }
                        text = final
                    }
                    try Task.checkCancellation()
                    let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !useStream { onTranscript?(final) }
                    ledger.settle(reservation, actual: cost)
                    updateDiagnostic(["phase": "completed", "complete": true, "errorCode": 0, "events": max(1, diagnostic["events"] as? Int ?? 0)])
                    return final
                } catch {
                    let failure = error as NSError
                    if failure.domain == NSURLErrorDomain { recordTransportFailure(error, endpoint: "audio/transcriptions", attempt: attempt + 1) }
                    guard attempt == 0, failure.domain == NSURLErrorDomain,
                          failure.code == URLError.networkConnectionLost.rawValue else { throw error }
                    try Task.checkCancellation()
                    // Recognition is not an executable action, but the first
                    // ambiguous upload may have been billed. Reserve it too.
                    riskReservation = try ledger.reserve(cost)
                    if useStream { onTranscript?("") }
                    updateDiagnostic(["phase": "reconnecting", "errorCode": failure.code])
                    onStatus?("Соединение прервалось · повторяю распознавание")
                    try await Task.sleep(nanoseconds: 250_000_000)
                    try Task.checkCancellation()
                }
            }
            throw OpenAIError.invalidResponse
        } catch {
            let failure = error as NSError
            if failure.domain == NSURLErrorDomain { recordTransportFailure(error, endpoint: "audio/transcriptions", attempt: diagnostic["attempt"] as? Int ?? 1) }
            updateDiagnostic(["phase": Task.isCancelled ? "cancelled" : "failed", "errorCode": failure.code])
            if useStream { onTranscript?("") }
            throw error
        }
    }

    private func streamTranscription(body: Data, boundary: String, key: String, reservation: BudgetLedger.Reservation,
                                     onTranscript: @MainActor (String) -> Void,
                                     onDiagnostic: @MainActor ([String: Any]) -> Void) async throws -> String {
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/transcriptions")!)
        request.timeoutInterval = 300
        request.httpMethod = "POST"; request.httpBody = body
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw OpenAIError.invalidResponse }
        return try await withTaskCancellationHandler(operation: {
            var stream = TranscriptStreamAccumulator()
            var receivedLines = 0
            var completedJSON = false
            let mime = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            let safeMIME = mime.contains("text/event-stream") ? "text/event-stream" : (mime.contains("json") ? "application/json" : "other")
            onDiagnostic(["phase": "reading", "httpstatus": http.statusCode, "contentType": safeMIME])
            defer {
                onDiagnostic(["lines":receivedLines, "events":stream.eventCount, "complete":stream.complete || completedJSON])
            }
            if !(200..<300).contains(http.statusCode) {
                var errorBody = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard errorBody.count < 64_000 else { break }
                    errorBody.append(byte)
                }
                let failure = recordFailure(http: http, data: errorBody, model: Self.transcriptionModel)
                if (400..<500).contains(http.statusCode) { ledger.settle(reservation, actual: 0) }
                throw failure.error
            }
            // The caller permits one connection-loss replay, reserving both
            // uploads. Parse/HTTP failures are never automatically replayed.
            var framer = TranscriptByteLineFramer()
            var jsonFallback = ""
            var isSSE = safeMIME == "text/event-stream"
            func consumeLine(_ line: String) throws -> String? {
                receivedLines += 1
                if !isSSE, line.hasPrefix("data:") || line.hasPrefix("event:") { isSSE = true }
                if !isSSE {
                    guard jsonFallback.utf8.count + line.utf8.count <= 64_000 else { throw OpenAIError.inputLimit }
                    jsonFallback += line
                    return nil
                }
                return try stream.consume(line:line)
            }
            // Foundation AsyncBytes.lines may omit empty lines, which are the
            // event boundaries in SSE. Frame the bytes ourselves instead.
            for try await byte in bytes {
                try Task.checkCancellation()
                guard let line = try framer.consume(byte:byte) else { continue }
                if let preview = try consumeLine(line) { onTranscript(preview) }
                if stream.complete { return stream.text }
            }
            if let line = try framer.flush(), let preview = try consumeLine(line) { onTranscript(preview) }
            if !isSSE {
                guard let data = jsonFallback.data(using: .utf8), let json = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any],
                      let text = json["text"] as? String else { throw OpenAIError.invalidResponse }
                completedJSON = true
                onTranscript(text)
                return text
            }
            if let preview = try stream.flush() { onTranscript(preview) }
            guard stream.complete else { throw OpenAIError.invalidResponse }
            return stream.text
        }, onCancel: { bytes.task.cancel() })
    }

    /// Start only the output transport handshake while transcription or Terra is
    /// working. Nothing is sent to the model and no response is generated here.
    /// Repeated calls keep one bounded lease; old idle leases are never renewed.
    func prepareSpeech() {
        guard speechTransport == .realtime else { return }
        if let prepared = preparedSpeech {
            let now = ProcessInfo.processInfo.systemUptime
            if now - prepared.startedAt < speechPreparationPolicy.lifetime, prepared.socket.isRunning {
                if !prepared.checking,
                   let verified = prepared.lastVerifiedAt,
                   now - verified >= speechPreparationPolicy.healthFreshness {
                    refreshPreparedSpeech(prepared)
                }
                return
            }
            cancelPreparedSpeech()
        }
        guard let key = try? apiKey() else { return }
        let socket = makeSpeechSocket(key: key)
        let prepared = PreparedSpeechConnection(socket: socket)
        preparedSpeech = prepared
        let timeout = speechPreparationPolicy.handshakeTimeout
        prepared.readiness = Task { [weak self, weak prepared] in
            let ready = await Self.checkSpeechSocket(socket, timeout: timeout, awaitSession: true)
            guard let prepared else { socket.close(); return false }
            prepared.checking = false
            if ready { prepared.lastVerifiedAt = ProcessInfo.processInfo.systemUptime }
            else if self?.preparedSpeech === prepared { self?.cancelPreparedSpeech() }
            return ready
        }
        let lifetime = speechPreparationPolicy.lifetime
        prepared.expiry = Task { [weak self, weak prepared] in
            do { try await Task.sleep(nanoseconds: UInt64(max(0, lifetime) * 1_000_000_000)) }
            catch { return }
            guard let self, let prepared, self.preparedSpeech === prepared else { return }
            self.cancelPreparedSpeech()
        }
    }

    /// Cancels only unused preparation. An active speech() is owned by its task
    /// and is cancelled through that task's existing cancellation handler.
    func cancelPreparedSpeech() {
        let prepared = preparedSpeech
        preparedSpeech = nil
        prepared?.close()
    }

    private func refreshPreparedSpeech(_ prepared: PreparedSpeechConnection) {
        prepared.checking = true
        let socket = prepared.socket
        let timeout = speechPreparationPolicy.pingTimeout
        prepared.readiness = Task { [weak self, weak prepared] in
            let ready = await Self.checkSpeechSocket(socket, timeout: timeout, awaitSession: false)
            guard let prepared else { socket.close(); return false }
            prepared.checking = false
            if ready { prepared.lastVerifiedAt = ProcessInfo.processInfo.systemUptime }
            else if self?.preparedSpeech === prepared { self?.cancelPreparedSpeech() }
            return ready
        }
    }

    private func makeSpeechSocket(key: String) -> any SpeechSocket {
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?model=\(OpenAIModels.realtimeSpeech)")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 35
        let socket: any SpeechSocket
        if let speechSocketFactory { socket = speechSocketFactory(request) }
        else {
            let task = session.webSocketTask(with: request)
            task.maximumMessageSize = 2_000_000
            socket = URLSessionSpeechSocket(task)
        }
        socket.resume()
        return socket
    }

    private static func checkSpeechSocket(_ socket: any SpeechSocket, timeout: TimeInterval,
                                          awaitSession: Bool) async -> Bool {
        do {
            return try await withTaskCancellationHandler(operation: {
                try await withThrowingTaskGroup(of: Bool.self) { group in
                    group.addTask {
                        if !awaitSession { try await socket.ping(); return true }
                        // A newly connected Realtime socket must announce itself.
                        // No client event is sent during preparation.
                        for _ in 0..<16 {
                            try Task.checkCancellation()
                            let packet = try await socket.receive()
                            let data: Data
                            switch packet {
                            case .string(let value): data = Data(value.utf8)
                            case .data(let value): data = value
                            @unknown default: continue
                            }
                            guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                            if event["type"] as? String == "session.created" { return true }
                            if event["type"] as? String == "error" { throw OpenAIError.voiceUnavailable }
                        }
                        throw OpenAIError.voiceUnavailable
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                        socket.close()
                        throw OpenAIError.timeout
                    }
                    defer { group.cancelAll() }
                    return try await group.next() ?? false
                }
            }, onCancel: { socket.close() })
        } catch { socket.close(); return false }
    }

    private func takeSpeechSocket(key: String) async throws -> (socket: any SpeechSocket, ready: Bool) {
        if let prepared = preparedSpeech, let readiness = prepared.readiness {
            preparedSpeech = nil
            prepared.expiry?.cancel()
            let socket = prepared.socket
            let ready = await withTaskCancellationHandler(operation: { await readiness.value }, onCancel: {
                readiness.cancel(); socket.close()
            })
            try Task.checkCancellation()
            let now = ProcessInfo.processInfo.systemUptime
            if ready, socket.isRunning, now - prepared.startedAt < speechPreparationPolicy.lifetime {
                // The handshake/background health check already confirmed fresh
                // sockets, so the normal speech path adds no ping round trip.
                var healthy = prepared.lastVerifiedAt.map { now - $0 < speechPreparationPolicy.healthFreshness } ?? false
                if !healthy { healthy = await Self.checkSpeechSocket(socket, timeout: speechPreparationPolicy.pingTimeout, awaitSession: false) }
                if healthy {
                    try Task.checkCancellation()
                    prepared.handedOff = true
                    return (socket, true)
                }
            }
            prepared.close()
        }
        try Task.checkCancellation()
        return (makeSpeechSocket(key: key), false)
    }

    /// One bounded text-to-audio response, with no microphone sent. An optional
    /// prepared transport is consumed once and closed after this response.
    /// Returns a mono 24kHz PCM WAV playable by AVAudioPlayer.
    func speech(text: String, voice: String = "marin", onPCM: (@MainActor (Data) -> Void)? = nil) async throws -> Data {
        if speechTransport == .speechAPI { return try await speechHTTP(text: text, voice: voice, onPCM: onPCM) }
        let spoken = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(450))
        guard !spoken.isEmpty else { throw OpenAIError.voiceUnavailable }
        let voiceID = DoppikoVoiceOption.normalizedID(voice)
        UserDefaults.standard.set(false, forKey: "doppiko.lastSpeechUsedPreparation")
        let hash = StableSpeechContract(model: OpenAIModels.realtimeSpeech, voice: voiceID).cacheKey(for: spoken)
        if let cached = speechCache[hash] {
            try Task.checkCancellation()
            cancelPreparedSpeech()
            onPCM?(Data(cached.dropFirst(44)))
            return cached
        }
        let key = try apiKey()
        let reservation = try ledger.reserve(Self.speechReservation(for: spoken))
        let generation = SpeechGenerationAttempt()
        do {
            let startedAt = ProcessInfo.processInfo.systemUptime
            let connection = try await takeSpeechSocket(key: key)
            UserDefaults.standard.set(connection.ready, forKey: "doppiko.lastSpeechUsedPreparation")
            let socket = connection.socket
            defer { socket.close() }
            let remaining = max(0.01, 35 - (ProcessInfo.processInfo.systemUptime - startedAt))
            let result: VoiceResult = try await withThrowingTaskGroup(of: VoiceResult.self) { group in
                group.addTask { [self] in try await self.receiveVoice(socket: socket, ready: connection.ready, spoken: spoken, voice: voiceID, generation: generation, onPCM: onPCM) }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    socket.close()
                    throw OpenAIError.timeout
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw OpenAIError.voiceUnavailable }
                return first
            }
            guard !result.pcm.isEmpty else { throw OpenAIError.voiceUnavailable }
            // If the server omits usage, keep the full reservation. Inferring audio
            // token counts from PCM duration could understate the provider's bill.
            let usageCost = result.cost ?? reservation.amount
            ledger.settle(reservation, actual: usageCost)
            let wav = Self.wav(result.pcm)
            speechCache[hash] = wav; speechOrder.append(hash)
            if speechOrder.count > 16 { speechCache.removeValue(forKey: speechOrder.removeFirst()) }
            return wav
        } catch {
            // A handshake alone cannot generate tokens. Once a response.create
            // send is attempted, retain the reserve for ambiguous failures.
            if !generation.started { ledger.settle(reservation, actual: 0) }
            throw error
        }
    }

    /// One dedicated TTS request per accepted answer. PCM is streamed as it
    /// arrives; partial failures are never regenerated or replayed.
    private func speechHTTP(text: String, voice: String,
                            onPCM: (@MainActor (Data) -> Void)?) async throws -> Data {
        try Task.checkCancellation()
        let spoken = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(450))
        guard !spoken.isEmpty else { throw OpenAIError.voiceUnavailable }
        let contract = StableSpeechContract(model: OpenAIModels.legacySpeech, voice: voice)
        let hash = contract.cacheKey(for: spoken)
        UserDefaults.standard.set(false, forKey: "doppiko.lastSpeechUsedPreparation")
        if let cached = speechCache[hash] {
            try Task.checkCancellation()
            onPCM?(Data(cached.dropFirst(44)))
            return cached
        }
        try rateLimitGate.check(model: contract.model)
        let key = try apiKey()
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/speech")!)
        request.httpMethod = "POST"; request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: contract.payload(for: spoken))
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        try Task.checkCancellation()
        let reservation = try ledger.reserve(contract.reservation(for: spoken))
        let transport = ResponseHTTPStream(configuration: session.configuration)
        defer { transport.cancel() }
        var started = false
        do {
            let result: (pcm: Data, cost: Double?) = try await withTaskCancellationHandler(operation: {
                try Task.checkCancellation()
                started = true; transport.start(request, hardTimeout: 60)
                var http: HTTPURLResponse?, errorBody = Data()
                var framer = ResponseByteLineFramer(), stream = SpeechAudioStreamAccumulator()
                for await _ in transport.events {
                    try Task.checkCancellation()
                    let batch = transport.take()
                    if let response = batch.response { http = response }
                    guard let response = http else {
                        if let completion = batch.completion { try completion.get() }
                        continue
                    }
                    if (200..<300).contains(response.statusCode) {
                        for byte in batch.data {
                            if let line = try framer.consume(byte: byte), let pcm = try stream.consume(line: line) {
                                try Task.checkCancellation(); onPCM?(pcm)
                            }
                        }
                        if stream.isComplete { return try stream.finish() }
                    } else if errorBody.count < 64_000 {
                        errorBody.append(batch.data.prefix(64_000 - errorBody.count))
                    }
                    guard let completion = batch.completion else { continue }
                    try completion.get()
                    guard (200..<300).contains(response.statusCode) else {
                        if (400..<500).contains(response.statusCode) { ledger.settle(reservation, actual: 0) }
                        throw recordFailure(http: response, data: errorBody, model: contract.model).error
                    }
                    if let line = try framer.flush(), let pcm = try stream.consume(line: line) { onPCM?(pcm) }
                    if let pcm = try stream.consume(line: "") { onPCM?(pcm) }
                    return try stream.finish()
                }
                throw OpenAIError.voiceUnavailable
            }, onCancel: { transport.cancel() })
            try Task.checkCancellation()
            ledger.settle(reservation, actual: result.cost ?? reservation.amount)
            let wav = Self.wav(result.pcm)
            speechCache[hash] = wav; speechOrder.append(hash)
            if speechOrder.count > 16 { speechCache.removeValue(forKey: speechOrder.removeFirst()) }
            return wav
        } catch {
            if !started { ledger.settle(reservation, actual: 0) }
            throw error
        }
    }

    private struct VoiceResult { let pcm: Data; let cost: Double? }
    @MainActor private final class SpeechGenerationAttempt { var started = false }

    nonisolated static func speechOutputTokenLimit(for spoken: String) -> Int {
        // Four output tokens per spoken character plus startup headroom is
        // generous for short confirmations; long replies retain the old cap.
        min(1536, max(256, min(450, spoken.count) * 4 + 128))
    }

    static func speechReservation(for spoken: String) -> Double {
        // Reserve every allowed output token at the highest output rate, plus
        // a UTF-8 input-token upper bound and framing overhead. Actual reported
        // usage still settles the charge; PCM duration is never a cost proxy.
        let inputBound = spoken.utf8.count + speechInstructions.utf8.count + 1024
        return (Double(speechOutputTokenLimit(for: spoken)) * 20 + Double(inputBound) * 0.60) / 1_000_000
    }

    /// Per-response overrides are documented for Realtime response.create.
    /// Inline text and audio settings remove the session.update acknowledgement
    /// round trip and avoid adding a separate conversation item.
    static func speechResponseEvent(for spoken: String, voice: String = "marin") -> [String:Any] {
        ["type":"response.create", "response":[
            "conversation":"none",
            "input":[["type":"message", "role":"user", "content":[["type":"input_text", "text":spoken]]]],
            "output_modalities":["audio"], "max_output_tokens":speechOutputTokenLimit(for: spoken),
            "instructions":speechInstructions,
            "tools":[],
            "audio":["output":["format":["type":"audio/pcm", "rate":24000], "voice":DoppikoVoiceOption.normalizedID(voice)]]
        ]]
    }

    private func receiveVoice(socket: any SpeechSocket, ready: Bool, spoken: String, voice: String, generation: SpeechGenerationAttempt,
                              onPCM: (@MainActor (Data) -> Void)?) async throws -> VoiceResult {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            var requested = ready; var pcm = Data()
            if ready {
                generation.started = true
                try await send(Self.speechResponseEvent(for: spoken, voice: voice), socket: socket)
            }
            while true {
                try Task.checkCancellation()
                let packet = try await socket.receive()
                let data: Data
                switch packet {
                case .string(let value): data = Data(value.utf8)
                case .data(let value): data = value
                @unknown default: continue
                }
                guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any], let type = event["type"] as? String else { continue }
                if type == "session.created", !requested {
                    try Task.checkCancellation()
                    requested = true
                    generation.started = true
                    try await send(Self.speechResponseEvent(for: spoken, voice: voice), socket: socket)
                }
                if type == "response.output_audio.delta" || type == "response.audio.delta",
                   let delta = event["delta"] as? String, let bytes = Data(base64Encoded: delta) {
                    guard pcm.count + bytes.count <= 1_800_000 else { throw OpenAIError.voiceUnavailable }
                    pcm.append(bytes)
                    onPCM?(bytes)
                }
                if type == "error" { throw OpenAIError.voiceUnavailable }
                if type == "response.done" {
                    let response = event["response"] as? [String: Any] ?? [:]
                    guard response["status"] as? String == "completed" else { throw OpenAIError.voiceUnavailable }
                    let usage = response["usage"] as? [String: Any] ?? [:]
                    let input = usage["input_token_details"] as? [String: Any] ?? [:]
                    let output = usage["output_token_details"] as? [String: Any] ?? [:]
                    let inputText = (input["text_tokens"] as? NSNumber)?.doubleValue ?? 0
                    let outputAudio = (output["audio_tokens"] as? NSNumber)?.doubleValue ?? 0
                    let outputText = (output["text_tokens"] as? NSNumber)?.doubleValue ?? 0
                    let cost: Double? = outputAudio > 0 ? (inputText * 0.60 + outputAudio * 20 + outputText * 2.40) / 1_000_000 : nil
                    return VoiceResult(pcm: pcm, cost: cost)
                }
            }
        }, onCancel: { socket.close() })
    }
    private func send(_ event: [String: Any], socket: any SpeechSocket) async throws {
        let data = try JSONSerialization.data(withJSONObject: event)
        guard let string = String(data: data, encoding: .utf8) else { throw OpenAIError.invalidResponse }
        try await socket.send(.string(string))
    }

    private func apiKey() throws -> String {
        if let key = keyProvider(), !key.isEmpty { return key }
        if KeychainStore.containsKey() { throw OpenAIError.keychain(errSecAuthFailed) }
        throw OpenAIError.missingKey
    }
    private func postResponseStream(payload: [String: Any], key: String, reservation: BudgetLedger.Reservation,
                                    previewCanvas: (@MainActor ([CanvasShape]) -> Void)?,
                                    onTextDelta: (@MainActor (String) -> Void)?,
                                    onPublicSpeech: (@MainActor (AISpeechTextUpdate) -> Void)?, responseTimeout: TimeInterval) async throws -> [String: Any] {
        ResponseTransportTrace.note("stream.enter")
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
        request.timeoutInterval = responseTimeout
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let customToolsOnly = (payload["tools"] as? [[String: Any]] ?? []).allSatisfy { $0["type"] as? String == "function" }
        var riskReservation: BudgetLedger.Reservation?
        var retrySendAttempted = false
        defer { if let riskReservation, !retrySendAttempted { ledger.settle(riskReservation, actual: 0) } }
        for attempt in 0...1 {
            try Task.checkCancellation()
            let transport = ResponseHTTPStream(configuration: session.configuration)
            defer { transport.cancel() }
            if riskReservation != nil { retrySendAttempted = true }
            do {
                return try await withTaskCancellationHandler(operation: {
                    ResponseTransportTrace.note("stream.operation.enter")
                    transport.start(request, hardTimeout: min(45, responseTimeout))
                    ResponseTransportTrace.note("stream.transport.started")
                    var http: HTTPURLResponse?
                    var errorBody = Data()
                    var framer = ResponseByteLineFramer()
                    var stream = ResponseStreamAccumulator()
                    var jsonFallback = ""
                    var isSSE = false
                    var lastPublishedAt: TimeInterval = 0
                    @MainActor func consume(_ line: String) throws {
                        if !isSSE, line.hasPrefix("data:") || line.hasPrefix("event:") { isSSE = true }
                        if !isSSE {
                            guard jsonFallback.utf8.count + line.utf8.count <= 2_000_000 else { throw OpenAIError.inputLimit }
                            jsonFallback += line + "\n"
                        } else {
                            let preview = try stream.consume(line: line, previewCanvas: previewCanvas)
                            for update in stream.takePublicSpeechUpdates() { onPublicSpeech?(update) }
                            if let preview {
                                let now = ProcessInfo.processInfo.systemUptime
                                if now - lastPublishedAt >= 0.06 {
                                    lastPublishedAt = now
                                    onTextDelta?(preview)
                                }
                            }
                        }
                    }
                    for await _ in transport.events {
                        try Task.checkCancellation()
                        let batch = transport.take()
                        if let response = batch.response {
                            http = response
                            isSSE = response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true
                        }
                        guard let response = http else {
                            if let completion = batch.completion { try completion.get() }
                            throw OpenAIError.invalidResponse
                        }
                        if (200..<300).contains(response.statusCode) {
                            for byte in batch.data {
                                if let line = try framer.consume(byte: byte) { try consume(line) }
                                if stream.terminalResponse != nil { return try stream.finish() }
                            }
                        } else if errorBody.count < 64_000 {
                            errorBody.append(batch.data.prefix(64_000 - errorBody.count))
                        }
                        guard let completion = batch.completion else { continue }
                        try completion.get()
                        if !(200..<300).contains(response.statusCode) {
                            let failure = recordFailure(http: response, data: errorBody, model: Self.model)
                            if (400..<500).contains(response.statusCode) { ledger.settle(riskReservation ?? reservation, actual: 0) }
                            throw failure.error
                        }
                        if let line = try framer.flush() { try consume(line) }
                        if !isSSE {
                            guard let data = jsonFallback.data(using: .utf8),
                                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw OpenAIError.invalidResponse }
                            return json
                        }
                        _ = try stream.flush(previewCanvas: previewCanvas)
                        for update in stream.takePublicSpeechUpdates() { onPublicSpeech?(update) }
                        return try stream.finish()
                    }
                    throw OpenAIError.responseIncomplete
                }, onCancel: { transport.cancel() })
            } catch {
                recordTransportFailure(error, endpoint: "responses", attempt: attempt + 1)
                let failure = error as NSError
                // Count bytes at the URLSession delegate, not only after the
                // consumer runs: buffered data also makes a replay ambiguous.
                guard attempt == 0, transport.receivedBytes == 0, customToolsOnly,
                      failure.domain == NSURLErrorDomain, failure.code == URLError.networkConnectionLost.rawValue else { throw error }
                try Task.checkCancellation()
                riskReservation = try ledger.reserve(reservation.amount)
                onStatus?("Соединение прервалось · подключаюсь снова")
                try await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        throw OpenAIError.responseIncomplete
    }
    private func postJSON(_ endpoint: String, payload: [String: Any], key: String, reservation: BudgetLedger.Reservation, responseTimeout: TimeInterval = 300) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: payload)
        let customToolsOnly: Bool
        if let tools = payload["tools"] {
            customToolsOnly = (tools as? [[String: Any]])?.allSatisfy { $0["type"] as? String == "function" } ?? false
        } else { customToolsOnly = true }
        let retryConnectionLoss = endpoint == "responses" && customToolsOnly
            && payload["stream"] as? Bool != true && payload["background"] as? Bool != true
        let result = try await postData(endpoint, body: data, contentType: "application/json", key: key,
                                        reservation: reservation, model: payload["model"] as? String ?? Self.model,
                                        retryConnectionLoss: retryConnectionLoss, responseTimeout: responseTimeout)
        guard let json = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any] else {
            if endpoint == "responses" {
                UserDefaults.standard.set(["status": "invalid_json", "invalidEnvelopeJSON": true,
                                           "time": Date().timeIntervalSince1970] as [String: Any],
                                          forKey: "doppiko.lastResponseMetadata")
            }
            throw OpenAIError.invalidResponse
        }
        return json
    }
    private func postData(_ endpoint: String, body: Data, contentType: String, key: String, reservation: BudgetLedger.Reservation,
                          model: String, retryConnectionLoss: Bool = false,
                          retryRateLimit: Bool = true,
                          responseTimeout: TimeInterval = 300,
                          onHTTPResponse: (@MainActor (HTTPURLResponse) -> Void)? = nil) async throws -> Data {
        ResponseTransportTrace.note("data.enter")
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/\(endpoint)")!)
        request.timeoutInterval = responseTimeout
        request.httpMethod = "POST"; request.httpBody = body
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        var riskReservation: BudgetLedger.Reservation?
        var retrySendAttempted = false
        defer {
            // A cancelled backoff never sent the second request. The first
            // ambiguous attempt keeps its original reserve.
            if let riskReservation, !retrySendAttempted { ledger.settle(riskReservation, actual: 0) }
        }
        for attempt in 0...1 {
            try Task.checkCancellation()
            let received: (Data, URLResponse)
            if riskReservation != nil { retrySendAttempted = true }
            do { ResponseTransportTrace.note("data.before.await"); received = try await session.data(for: request); ResponseTransportTrace.note("data.after.await") }
            catch {
                let code = (error as NSError).domain == NSURLErrorDomain ? (error as NSError).code : nil
                recordTransportFailure(error, endpoint: endpoint, attempt: attempt + 1)
                guard retryConnectionLoss, endpoint == "responses", attempt == 0,
                      code == URLError.networkConnectionLost.rawValue else { throw error }
                try Task.checkCancellation()
                // No executable calls were returned to the app. Built-in tools
                // are excluded above; the unknown first generation may still
                // be billed, so a second complete reserve is mandatory.
                riskReservation = try ledger.reserve(reservation.amount)
                onStatus?("Соединение прервалось · подключаюсь снова")
                try await Task.sleep(nanoseconds: 250_000_000)
                try Task.checkCancellation()
                continue
            }
            let (data, response) = received
            guard let http = response as? HTTPURLResponse else { throw OpenAIError.invalidResponse }
            onHTTPResponse?(http)
            if (200..<300).contains(http.statusCode) { return data }
            let failure = recordFailure(http: http, data: data, model: model)
            if retryRateLimit, http.statusCode == 429, ["rate_limit_exceeded", "slow_down"].contains(failure.code),
               attempt == 0, let delay = failure.retryAfter, delay <= 12 {
                onStatus?("OpenAI ограничил частоту · жду \(Int(ceil(delay))) с")
                do { try await Task.sleep(nanoseconds: UInt64((delay + 0.1) * 1_000_000_000)); try Task.checkCancellation() }
                catch { ledger.settle(reservation, actual: 0); throw error }
                continue
            }
            // Rejected requests are not billed; ambiguous transport errors keep
            // their conservative reserve rather than falsely refund spending.
            if (400..<500).contains(http.statusCode) { ledger.settle(reservation, actual: 0) }
            throw failure.error
        }
        throw OpenAIError.invalidResponse
    }
    private func recordTransportFailure(_ error: Error, endpoint: String, attempt: Int) {
        let failure = error as NSError
        let category: String
        let code = failure.domain == NSURLErrorDomain ? failure.code : nil
        switch code {
        case URLError.networkConnectionLost.rawValue: category = "network_connection_lost"
        case URLError.cancelled.rawValue: category = "cancelled"
        case URLError.timedOut.rawValue: category = "timed_out"
        default: category = "transport_error"
        }
        UserDefaults.standard.set(["endpoint": endpoint == "responses" ? "responses" : (endpoint == "audio/transcriptions" ? "audio/transcriptions" : "other"),
                                   "category": category, "code": failure.code, "attempt": attempt, "time": Date().timeIntervalSince1970] as [String: Any],
                                  forKey: "doppiko.lastTransportError")
    }
    private struct HTTPFailure {
        let code: String
        let retryAfter: TimeInterval?
        let error: OpenAIError
    }
    private func recordFailure(http: HTTPURLResponse, data: Data, model: String) -> HTTPFailure {
        let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any]
        let apiError = envelope?["error"] as? [String:Any] ?? [:]
        func identifier(_ value: Any?) -> String {
            guard let s = value as? String, !s.isEmpty, s.count <= 100, !s.hasPrefix("sk-"),
                  s.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.[]-").contains($0) }) else { return "unknown" }
            return s
        }
        let code = identifier(apiError["code"]), type = identifier(apiError["type"])
        let parameter = identifier(apiError["param"])
        let message = apiError["message"] as? String ?? ""
        let compatibility = message.contains("Computer tool cannot use multiple image inputs")
            ? "computer_single_image_required"
            : (message.contains("cannot be used with reasoning.effort 'minimal'") && message.contains("web_search")
                ? "web_search_requires_reasoning" : "unknown")
        let header = http.value(forHTTPHeaderField: "Retry-After")
        let dateFormat = DateFormatter(); dateFormat.locale = Locale(identifier: "en_US_POSIX")
        dateFormat.timeZone = TimeZone(secondsFromGMT: 0); dateFormat.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let parsed = header.flatMap { Double($0) ?? dateFormat.date(from: $0).map { max(0, $0.timeIntervalSinceNow) } }
        let retryAfter = parsed.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        UserDefaults.standard.set(["httpstatus":http.statusCode, "code":code, "type":type, "param":parameter, "compatibility":compatibility, "model":model,
                                   "time":Date().timeIntervalSince1970, "retryAfter":retryAfter ?? -1] as [String:Any], forKey:"doppiko.lastAPIError")
        if http.statusCode == 429, ["rate_limit_exceeded", "slow_down"].contains(code), let delay = retryAfter {
            let until = rateLimitGate.record(model: model, delay: delay)
            if model == Self.model { onCooldown?(until) }
        }
        let suffix = retryAfter.flatMap { $0 > 0 ? ":\($0)" : nil } ?? ""
        let detail = http.statusCode == 429 ? code + suffix
            : (http.statusCode == 400 ? (compatibility == "computer_single_image_required" ? "Computer Use принимает один снимок экрана на запрос." : "OpenAI отклонил параметр: \(parameter). Код: \(code).")
               : (http.statusCode >= 500 ? "Попробуйте позже." : "Проверьте настройки подключения."))
        return HTTPFailure(code: code, retryAfter: retryAfter, error: .service(http.statusCode, detail))
    }
    nonisolated static func inputEstimate(_ input: [[String: Any]]) -> (tokens: Int, images: Int) {
        ResponseTransportTrace.note("estimate.input.enter")
        var textBytes = 0; var imageTokens = 0; var images = 0
        var pending: [Any] = [input]
        var visited = 0
        let maximumNodes = 100_000
        while let value = pending.popLast() {
            visited += 1
            guard visited <= maximumNodes else { return (max(90_001, textBytes + imageTokens), images) }
            if let dictionary = value as? [String: Any] {
                if ["input_image", "computer_screenshot"].contains(dictionary["type"] as? String ?? "") {
                    images += 1
                    imageTokens += imageTokenEstimate(dataURL: dictionary["image_url"] as? String)
                    continue
                }
                guard dictionary.count <= maximumNodes - visited - pending.count else {
                    return (max(90_001, textBytes + imageTokens), images)
                }
                for (key, child) in dictionary where key != "image_url" { pending.append(child) }
            } else if let array = value as? [Any] {
                guard array.count <= maximumNodes - visited - pending.count else {
                    return (max(90_001, textBytes + imageTokens), images)
                }
                pending.append(contentsOf: array)
            } else if let text = value as? String {
                let (total, overflow) = textBytes.addingReportingOverflow(text.utf8.count)
                guard !overflow else { return (90_001, images) }
                textBytes = total
            }
        }
        ResponseTransportTrace.note("estimate.input.ready")
        return (textBytes + imageTokens, images)
    }
    nonisolated static func imageTokenEstimate(dataURL: String?) -> Int {
        // Local budgeting assumption, NOT a published Terra image-token formula.
        // The official image guide does not yet list Terra's patch multiplier.
        // Our bounded screenshots use a generous 4 tokens per 32px patch plus
        // 1024 overhead, then reconcile against server usage. Unknown imagery
        // retains the previous 16k reserve. No cache-hit discount is assumed.
        guard let dataURL, dataURL.hasPrefix("data:image/"), dataURL.utf8.count <= 12_000_000,
              let comma = dataURL.firstIndex(of: ","),
              let bytes = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache:false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String:Any],
              let width = (info[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let height = (info[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= 1536, height <= 1536 else { return 16_000 }
        return ((width + 31) / 32) * ((height + 31) / 32) * 4 + 1024
    }
    nonisolated static func reservationEstimate(input: [[String:Any]], tools: [[String:Any]], instructions: String,
                                    reasoningEffort: String = "none", previousContextTokens: Int = 0,
                                    maxOutputTokens: Int? = nil) -> Double {
        let estimate = inputEstimate(input)
        return reservationEstimate(estimatedInputTokens: max(0, previousContextTokens) + estimate.tokens,
                                   tools: tools, instructions: instructions, reasoningEffort: reasoningEffort,
                                   maxOutputTokens: maxOutputTokens)
    }
    nonisolated static func outputTokenLimit(reasoningEffort: String, maxOutputTokens: Int? = nil, tools: [[String: Any]] = []) -> Int {
        let effective = OpenAIModels.reasoningEffort(reasoningEffort, tools: tools)
        return AIOutputRecoveryPolicy.outputLimit(reasoningEffort: effective == "minimal" ? "none" : effective, requested: maxOutputTokens)
    }
    nonisolated private static func reservationEstimate(estimatedInputTokens: Int, tools: [[String:Any]], instructions: String,
                                             reasoningEffort: String, maxOutputTokens: Int? = nil) -> Double {
        ResponseTransportTrace.note("estimate.reserve.enter")
        let schemaBytes = (try? JSONSerialization.data(withJSONObject: tools).count) ?? 0
        let rates = AIModelRates.standard(for: model)
        let outputLimit = outputTokenLimit(reasoningEffort: reasoningEffort, maxOutputTokens: maxOutputTokens, tools: tools)
        let web = AIWebSearchPricing.isEnabled(in: tools)
        let webReserve = web ? AIWebSearchPricing.searchCallUSD + Double(AIWebSearchPricing.contentReservationTokens) * rates.cacheWrite / 1_000_000 : 0
        ResponseTransportTrace.note("estimate.reserve.ready")
        return max(0.0005, Double(estimatedInputTokens + schemaBytes + instructions.utf8.count + 1600) * rates.cacheWrite / 1_000_000
                   + Double(outputLimit) * rates.output / 1_000_000) + webReserve
    }
    nonisolated static func wav(_ pcm: Data) -> Data {
        var result = Data()
        func ascii(_ value: String) { result.append(Data(value.utf8)) }
        func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { result.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { result.append(contentsOf: $0) } }
        ascii("RIFF"); u32(UInt32(36 + pcm.count)); ascii("WAVEfmt "); u32(16)
        u16(1); u16(1); u32(24_000); u32(48_000); u16(2); u16(16)
        ascii("data"); u32(UInt32(pcm.count)); result.append(pcm)
        return result
    }
}
