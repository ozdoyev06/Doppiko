import Foundation
import Network
import UIKit
import AVFoundation
import Combine
import Security
import CryptoKit

private final class OneShotResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false
    func resume(_ continuation: CheckedContinuation<Void, Error>, error: Error? = nil) {
        lock.lock()
        guard !didResume else { lock.unlock(); return }
        didResume = true
        lock.unlock()
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }
}

@MainActor
final class PhoneLink: ObservableObject {
    struct Message: Identifiable, Codable {
        let id: String
        let role: String
        let text: String
    }

    struct Chat: Identifiable, Equatable {
        let id: String
        let title: String
        let date: Date?
    }

    @Published private(set) var chats: [Chat] = []
    @Published private(set) var chatID = ""
    @Published private(set) var supportsHistory = false
    @Published private(set) var macs: [NWBrowser.Result] = []
    @Published private(set) var connectedName = ""
    @Published private(set) var connected = false
    @Published private(set) var paired = false
    @Published private(set) var busy = false
    @Published private(set) var status = PhoneCopy.text("Looking for your Mac on this network", "Ищем Mac в этой сети")
    @Published private(set) var messages: [Message] = []
    @Published private(set) var streaming = ""
    @Published private(set) var transcriptPreview = ""
    @Published private(set) var screen: UIImage?
    @Published private(set) var screenAvailable = false
    @Published private(set) var sending = false
    private var recordingSeconds: TimeInterval = 0
    @Published private(set) var microphoneLevel: CGFloat = 0
    @Published private(set) var connecting = false
    private var browser: NWBrowser?
    private var connection: NWConnection?
    @Published private(set) var manualActive = false
    @Published private(set) var manualPaused = false
    @Published private(set) var controlBlocker: String?
    @Published private(set) var controlStateKnown = false
    private var supportsSilentControl = false
    private var nextControlAttempt = Date.distantPast
    private var wantsManual = UserDefaults.standard.bool(forKey: "doppiko.phone.resume-control")
    @Published private(set) var macPointer: CGPoint?
    @Published private(set) var assistantPointer: CGPoint?
    private(set) var speechVoice = "marin"

    var controlHelp: String? {
        switch controlBlocker {
        case "accessibility":
            return PhoneCopy.text("On Mac, open System Settings → Privacy & Security → Accessibility and enable Doppiko.",
                                  "На Mac откройте «Системные настройки → Конфиденциальность и безопасность → Универсальный доступ» и включите Doppiko.")
        case "screen_permission":
            return PhoneCopy.text("Allow Screen Recording for Doppiko in System Settings on Mac.",
                                  "Разрешите Doppiko запись экрана в системных настройках Mac.")
        case "disabled":
            return PhoneCopy.text("Turn on Screen and Control in Doppiko settings on Mac.",
                                  "Включите «Экран» и «Управление» в настройках Doppiko на Mac.")
        case "locked":
            return PhoneCopy.text("Unlock your Mac to control it.", "Разблокируйте Mac, чтобы управлять им.")
        default:
            return nil
        }
    }
    @Published private(set) var manualCode: String?
    @Published private(set) var manualError: String?
    private var manualKey: SymmetricKey?
    private var manualGeneration = UUID()
    private var manualStarting = false
    private var manualSequence = 0
    private var manualQueue: [[String: Any]] = []
    private var manualDrain: Task<Void, Never>?
    private var manualKeepAlive: Task<Void, Never>?

    @Published var replyOnMac = UserDefaults.standard.bool(forKey: "doppiko.phone.reply-on-mac") {
        didSet { UserDefaults.standard.set(replyOnMac, forKey: "doppiko.phone.reply-on-mac") }
    }
    @Published private(set) var spokenReply: Message?
    private struct SpeechReceipt: Codable {
        let baseline: Set<String>
        let expires: Date
    }
    private static let receiptKey = "doppiko.phone.pending-mac-speech"
    private var waitingForPhoneSpeech: SpeechReceipt? = UserDefaults.standard.data(forKey: receiptKey)
        .flatMap { try? JSONDecoder().decode(SpeechReceipt.self, from: $0) } {
        didSet {
            UserDefaults.standard.set(waitingForPhoneSpeech.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.receiptKey)
        }
    }

    func acknowledgeSpeech(_ id: String) {
        guard spokenReply?.id == id else { return }
        waitingForPhoneSpeech = nil
        spokenReply = nil
    }

    private func rememberControl(_ enabled: Bool) {
        wantsManual = enabled
        UserDefaults.standard.set(enabled, forKey: "doppiko.phone.resume-control")
    }

    private func controllerIdentity() -> Curve25519.Signing.PrivateKey? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "app.doppiko.phone.control",
                                    kSecAttrAccount as String: "controller"]
        var read = query
        read[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data {
            return try? Curve25519.Signing.PrivateKey(rawRepresentation: bytes)
        }
        guard status == errSecItemNotFound else { return nil }
        let key = Curve25519.Signing.PrivateKey()
        var item = query
        item[kSecValueData as String] = key.rawRepresentation
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess ? key : nil
    }

    func startManual(automatically: Bool = false) async {
        guard foreground, screenVisible, connected, controlStateKnown, manualKey == nil,
              !manualStarting, controlBlocker == nil else { return }
        if !automatically { rememberControl(true) }
        manualError = nil
        manualStarting = true
        defer { manualStarting = false }
        let generation = manualGeneration
        let local = Curve25519.KeyAgreement.PrivateKey()
        let bytes = local.publicKey.rawRepresentation
        do {
            let response = try await exchange(["action": "control_begin", "commitment": Data(SHA256.hash(data: bytes)).base64EncodedString()], timeoutSeconds: 4)
            guard response["ok"] as? Bool == true,
                  let encoded = response["key"] as? String, let remote = Data(base64Encoded: encoded) else {
                controlBlocker = response["controlBlocker"] as? String
                if response["controlRetry"] as? Bool == true || automatically {
                    nextControlAttempt = Date().addingTimeInterval(0.75)
                } else {
                    manualError = controlHelp ?? response["error"] as? String
                }
                return
            }
            let key = try controlKey(local, remote, transcript: bytes + remote)
            guard generation == manualGeneration, foreground else { return }
            if !automatically { manualCode = controlCode(key) }
            var proof = ["action": "control_reveal", "key": bytes.base64EncodedString()]
            if automatically { proof["silent"] = "1" }
            if let signer = controllerIdentity() {
                proof["identity"] = signer.publicKey.rawRepresentation.base64EncodedString()
                let transcript = Data("Doppiko control identity v1".utf8) + bytes + remote
                proof["signature"] = try signer.signature(for: transcript).base64EncodedString()
            }
            let reveal = try await exchange(proof, timeoutSeconds: 4)
            guard generation == manualGeneration, foreground else { return }
            guard reveal["ok"] as? Bool == true else {
                resetManual()
                if reveal["controlApprovalRequired"] as? Bool == true { rememberControl(false) }
                else if automatically { nextControlAttempt = Date().addingTimeInterval(0.75) }
                else { manualError = reveal["error"] as? String }
                return
            }
            manualKey = key
            manualKeepAlive = Task { [weak self] in
                while !Task.isCancelled {
                    self?.manualEvent("ping")
                    do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
                }
            }
        } catch {
            guard generation == manualGeneration else { return }
            resetManual()
            nextControlAttempt = Date().addingTimeInterval(0.75)
            await recoverTransport()
        }
    }

    func manualEvent(_ kind: String, x: Double = 0, y: Double = 0, delta: Double = 0, text: String = "") {
        guard manualKey != nil, manualActive || kind == "ping" || kind == "end" else { return }
        guard !manualPaused || ["ping", "end", "release"].contains(kind) else { return }
        if kind == "ping", manualQueue.contains(where: { $0["kind"] as? String == "ping" }) { return }
        if kind == "end" { manualKeepAlive?.cancel(); manualQueue.removeAll() }
        let input: [String: Any] = ["kind": kind, "x": x, "y": y, "delta": delta, "text": text]
        if kind == "move", manualQueue.last?["kind"] as? String == "move" {
            manualQueue[manualQueue.count - 1] = input
        } else {
            guard manualQueue.count < 18 || kind == "release" || kind == "end" else { return }
            manualQueue.append(input)
        }
        guard manualDrain == nil else { return }
        let generation = manualGeneration
        manualDrain = Task {
            defer { if manualGeneration == generation { manualDrain = nil } }
            while generation == manualGeneration, let key = manualKey, !manualQueue.isEmpty {
                var input = manualQueue.removeFirst()
                manualSequence += 1
                input["seq"] = manualSequence
                do {
                    let data = try JSONSerialization.data(withJSONObject: input)
                    let box = try AES.GCM.seal(data, using: key)
                    guard let packet = box.combined else { resetManual(); return }
                    let result = try await exchange(["action": "control_event", "event": packet.base64EncodedString()])
                    guard generation == manualGeneration else { return }
                    if input["kind"] as? String == "end" { resetManual(); return }
                    guard result["ok"] as? Bool == true else {
                        resetManual()
                        controlBlocker = result["controlBlocker"] as? String
                        if controlBlocker == nil { nextControlAttempt = Date().addingTimeInterval(0.35) }
                        return
                    }
                    manualActive = result["ready"] as? Bool == true
                    let paused = result["paused"] as? Bool == true
                    if paused && !manualPaused {
                        manualQueue.removeAll { !["ping", "end", "release"].contains($0["kind"] as? String ?? "") }
                    }
                    if manualPaused != paused { manualPaused = paused }
                    if result["applied"] as? Bool == false, !paused, input["kind"] as? String != "ping" {
                        manualError = PhoneCopy.text("Mac could not apply this input.", "Mac не принял это действие.")
                    } else if manualError != nil { manualError = nil }
                    if manualActive { manualCode = nil }
                } catch {
                    if generation == manualGeneration { resetManual() }
                    return
                }
            }
        }
    }

    func stopManual(preserveChoice: Bool = false) {
        if !preserveChoice { rememberControl(false) }
        manualError = nil
        if manualKey == nil { resetManual() }
        else { manualEvent("end") }
    }

    private func resetManual() {
        manualGeneration = UUID()
        manualKeepAlive?.cancel()
        manualKeepAlive = nil
        manualDrain?.cancel()
        manualDrain = nil
        manualQueue.removeAll()
        manualKey = nil
        manualSequence = 0
        manualActive = false
        manualPaused = false
        manualCode = nil
    }

    private var polling: Task<Void, Never>?
    private var discoveryRecovery: Task<Void, Never>?
    private var supportsScreenFrames = false
    private var lastStateSync = Date.distantPast
    private var exchangeInProgress = false
    private var exchangeWaiters: [CheckedContinuation<Void, Never>] = []
    private var foreground = true
    private var screenVisible = false
    private var lastEndpoint: NWEndpoint?
    private var reconnectAfter = Date.distantPast
    private var reconnectDelay: TimeInterval = 0.5
    private var autoReconnectEnabled = !UserDefaults.standard.bool(forKey: "doppiko.phone.disconnected")
    private var clientID: String { UserDefaults.standard.string(forKey: "doppiko.phone.clientID") ?? "" }
    private var savedMacName: String { UserDefaults.standard.string(forKey: "doppiko.phone.macName") ?? "" }
    private var savedEndpoint: NWEndpoint? {
        let defaults = UserDefaults.standard
        if let address = defaults.string(forKey: "doppiko.phone.directAddress"),
           let number = defaults.object(forKey: "doppiko.phone.directPort") as? Int,
           let endpoint = Self.directEndpoint("\(address):\(number)") {
            return endpoint
        }
        if let name = defaults.string(forKey: "doppiko.phone.service") ?? (savedMacName.isEmpty ? nil : savedMacName) {
            if let discovered = macs.first(where: { serviceName($0) == name }) { return discovered.endpoint }
            return .service(name: name, type: "_doppiko._tcp", domain: "local.", interface: nil)
        }
        return nil
    }

    nonisolated static func directEndpoint(_ address: String) -> NWEndpoint? {
        let parts = address.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let ip = IPv4Address(String(parts[0])),
              let number = parts.count == 2 ? UInt16(parts[1]) : 47629,
              number > 0, let port = NWEndpoint.Port(rawValue: number) else { return nil }
        let octets = ip.debugDescription.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return nil }
        let first = octets[0], second = octets[1]
        let privateAddress = first == 10 || (first == 172 && (16...31).contains(second))
            || (first == 192 && second == 168) || (first == 100 && (64...127).contains(second))
            || (first == 169 && second == 254)
        guard privateAddress else { return nil }
        return .hostPort(host: .ipv4(ip), port: port)
    }

    private static func localNetworkParameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        return parameters
    }

    private func restorePairing() {
        guard foreground, autoReconnectEnabled, !connected, !connecting, savedToken != nil else { return }
        paired = true
        connectedName = savedMacName
        status = PhoneCopy.text("Connecting to Mac…", "Подключаюсь к Mac…")
        if let endpoint = lastEndpoint ?? savedEndpoint {
            Task { await resume(endpoint) }
        }
    }

    private var savedToken: String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "app.doppiko.phone.session",
                                    kSecAttrAccount as String: "primary",
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    @Published private(set) var requestError: String?

    func setScreenVisible(_ visible: Bool) {
        screenVisible = visible
        if !visible { stopManual(preserveChoice: true) }
        else { restoreControlIfNeeded() }
    }

    private func restoreControlIfNeeded() {
        if supportsSilentControl && wantsManual && foreground && screenVisible && connected && controlStateKnown && controlBlocker == nil
            && manualKey == nil && !manualStarting && Date() >= nextControlAttempt {
            Task { await startManual(automatically: true) }
        }
    }
    private var standaloneVoiceHandler: ((Data) async -> Void)?
    private var audioRecorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var recordingTimer: Timer?
    private static let maximumRecordingSeconds: TimeInterval = 600
    @Published private(set) var listening = false
    @Published private(set) var recordingError: String?
    private var preparingRecording = false

    func start() {
        guard foreground, browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_doppiko._tcp", domain: "local."), using: Self.localNetworkParameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.macs = results.sorted { $0.endpoint.debugDescription < $1.endpoint.debugDescription }
                if self.foreground, self.autoReconnectEnabled, !self.connected, !self.connecting, self.savedToken != nil,
                   let saved = results.first(where: { self.serviceName($0) == (UserDefaults.standard.string(forKey: "doppiko.phone.service") ?? self.savedMacName) }) {
                    guard self.savedEndpoint == saved.endpoint || self.lastEndpoint == saved.endpoint else { return }
                    self.lastEndpoint = saved.endpoint
                    self.reconnectAfter = .distantPast
                    Task { await self.resume(saved.endpoint) }
                }
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                if case .failed = state {
                    self?.status = PhoneCopy.text("Mac discovery is unavailable", "Поиск Mac недоступен")
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
        restorePairing()
        if discoveryRecovery == nil {
            discoveryRecovery = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled, self.foreground else { return }
                    if !self.connected && !self.connecting && self.autoReconnectEnabled,
                       let endpoint = self.lastEndpoint ?? self.savedEndpoint {
                        await self.resume(endpoint)
                    }
                }
            }
        }

    }

    func refreshDiscovery() {
        guard foreground, !paired else { return }
        browser?.cancel()
        browser = nil
        macs = []
        status = PhoneCopy.text("Looking for your Mac on this network", "Ищем Mac в этой сети")
        start()
    }

    func setForeground(_ value: Bool) {
        guard foreground != value else { return }
        foreground = value
        if value {
            reconnectAfter = .distantPast
            start()
            if connected { startPolling() }
        } else {
            stopManual(preserveChoice: true)
            controlStateKnown = false
            discoveryRecovery?.cancel(); discoveryRecovery = nil
            browser?.cancel(); browser = nil
            cancelRecording()
            // Keep observing a running task while iOS still schedules the app.
            // A later foreground handshake revalidates any suspended connection.
            if !busy && !sending && waitingForPhoneSpeech == nil { suspendTransport() }
        }
    }

    private func suspendTransport() {
        polling?.cancel(); polling = nil
        connection?.cancel(); connection = nil
        connected = false
    }

    func connect(_ endpoint: NWEndpoint, code: String) async {
        guard !connecting else { return }
        connecting = true
        defer { connecting = false }
        closeTransport()
        do {
            try await openConnection(endpoint)
            connected = true
            let id = clientID.isEmpty ? UUID().uuidString.replacingOccurrences(of: "-", with: "") : clientID
            UserDefaults.standard.set(id, forKey: "doppiko.phone.clientID")
            let response = try await exchange(["action": "pair", "code": code, "clientID": id])
            guard response["ok"] as? Bool == true else {
                throw LinkError.rejected(response["error"] as? String ?? PhoneCopy.text("Code not accepted", "Код не принят"))
            }
            guard let token = response["token"] as? String, save(token: token) else {
                throw LinkError.rejected(PhoneCopy.text("Could not save this secure session", "Не удалось сохранить защищённую сессию"))
            }
            paired = true
            autoReconnectEnabled = true
            connectedName = response["name"] as? String ?? endpoint.debugDescription
            UserDefaults.standard.set(connectedName, forKey: "doppiko.phone.macName")
            UserDefaults.standard.set(false, forKey: "doppiko.phone.disconnected")
            let defaults = UserDefaults.standard
            defaults.removeObject(forKey: "doppiko.phone.directAddress")
            defaults.removeObject(forKey: "doppiko.phone.directPort")
            if case let .service(name, _, _, _) = endpoint {
                defaults.set(name, forKey: "doppiko.phone.service")
            } else if case let .hostPort(.ipv4(ip), port) = endpoint {
                defaults.set(ip.debugDescription, forKey: "doppiko.phone.directAddress")
                defaults.set(Int(port.rawValue), forKey: "doppiko.phone.directPort")
                defaults.removeObject(forKey: "doppiko.phone.service")
            }
            lastEndpoint = endpoint
            status = PhoneCopy.text("Connected to ", "Подключено к ") + connectedName
            startPolling()
        } catch {
            disconnect()
            status = error.localizedDescription
        }
    }

    func beginPairing(_ endpoint: NWEndpoint) async {
        guard !connecting else { return }
        connecting = true
        autoReconnectEnabled = false
        defer { connecting = false }
        closeTransport()
        do {
            try await openConnection(endpoint)
            let result = try await exchange(["action": "beginPairing"])
            guard result["ok"] as? Bool == true else {
                throw LinkError.rejected(result["error"] as? String ?? PhoneCopy.text("Could not start pairing", "Не удалось начать сопряжение"))
            }
            lastEndpoint = endpoint
            status = PhoneCopy.text("Enter the code shown on your Mac", "Введите код, показанный на Mac")
        } catch {
            connection?.cancel(); connection = nil
            status = error.localizedDescription
        }
    }

    private func resume(_ endpoint: NWEndpoint) async {
        guard foreground, !Task.isCancelled, !connecting, !connected, Date() >= reconnectAfter,
              autoReconnectEnabled, let token = savedToken, !clientID.isEmpty else { return }
        connecting = true
        defer { connecting = false }
        do {
            try await openConnection(endpoint, timeout: 3)
            guard foreground, autoReconnectEnabled else { throw CancellationError() }
            let response = try await exchange(["action": "resume", "clientID": clientID, "token": token], timeoutSeconds: 3)
            guard foreground, autoReconnectEnabled, response["ok"] as? Bool == true else { throw LinkError.disconnected }
            controlStateKnown = false
            controlBlocker = nil
            manualError = nil
            lastStateSync = .distantPast
            paired = true; connected = true
            reconnectDelay = 0.5; reconnectAfter = .distantPast
            connectedName = response["name"] as? String ?? savedMacName
            lastEndpoint = endpoint
            status = PhoneCopy.text("Connected to ", "Подключено к ") + connectedName
            startPolling()
        } catch {
            connection?.cancel(); connection = nil
            connected = false
            reconnectAfter = Date().addingTimeInterval(reconnectDelay)
            reconnectDelay = min(8, reconnectDelay * 2)
            status = PhoneCopy.text("Mac is offline · reconnecting automatically", "Mac не в сети · переподключаемся автоматически")
        }
    }

    private func save(token: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "app.doppiko.phone.session",
                                    kSecAttrAccount as String: "primary"]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private func openConnection(_ endpoint: NWEndpoint, timeout: Double = 8) async throws {
        let connection = NWConnection(to: endpoint, using: Self.localNetworkParameters())
        self.connection = connection
        let deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, self?.connection === connection else { return }
            connection.cancel()
        }
        defer { deadline.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = OneShotResumeGate()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: gate.resume(continuation)
                case .failed(let error): gate.resume(continuation, error: error)
                case .cancelled: gate.resume(continuation, error: LinkError.disconnected)
                default: break
                }
            }
            connection.start(queue: .main)
        }
    }

    func send(_ text: String) async -> Bool {
        guard paired, !busy, !sending, !listening else { return false }
        requestError = nil
        sending = true
        defer { sending = false }
        do {
            let onMac = replyOnMac
            let older = Set(messages.map(\.id))
            let result = try await exchange(["action": "send", "text": text, "speaker": onMac ? "mac" : "phone"])
            if result["ok"] as? Bool == true {
                waitingForPhoneSpeech = onMac ? nil : .init(baseline: older, expires: Date().addingTimeInterval(86_400))
            }
            await refresh()
            if result["ok"] as? Bool != true {
                requestError = result["error"] as? String ?? PhoneCopy.text("Request was not accepted", "Запрос не принят")
                return false
            } else {
                status = PhoneCopy.text("Request sent to Mac", "Запрос отправлен на Mac")
            }
            return true
        } catch {
            requestError = PhoneCopy.text("Connection interrupted · checking the Mac link", "Соединение прервано · восстанавливаю связь с Mac")
            await recoverTransport()
            return false
        }
    }

    func selectChat(_ id: String?) async -> Bool {
        guard connected, supportsHistory, !busy, !sending, !listening else { return false }
        sending = true
        defer { sending = false }
        do {
            let result = try await exchange(id.map { ["action": "open_chat", "id": $0] } ?? ["action": "new_chat"])
            guard result["ok"] as? Bool == true else {
                requestError = result["error"] as? String
                return false
            }
            requestError = nil
            await refresh()
            return true
        } catch {
            requestError = PhoneCopy.text("Connection interrupted", "Соединение прервано")
            await recoverTransport()
            return false
        }
    }

    func stopTask() async {
        waitingForPhoneSpeech = nil
        guard paired else { return }
        do { _ = try await exchange(["action": "stop"]); await refresh() }
        catch {
            status = PhoneCopy.text("Connection interrupted · reconnecting", "Соединение прервано · переподключаемся")
            await recoverTransport()
        }
    }

    func disconnect() {
        autoReconnectEnabled = false
        rememberControl(false)
        UserDefaults.standard.set(true, forKey: "doppiko.phone.disconnected")
        closeTransport()
        connected = false; paired = false; connectedName = ""; screen = nil; screenAvailable = false
        busy = false; streaming = ""; chats = []; chatID = ""; supportsHistory = false; messages = []
    }

    private func closeTransport() {
        waitingForPhoneSpeech = nil
        resetManual()
        polling?.cancel(); polling = nil
        cancelRecording()
        connection?.cancel(); connection = nil
        connected = false; paired = false; connectedName = ""; screen = nil; screenAvailable = false
        busy = false; streaming = ""; chats = []; chatID = ""; supportsHistory = false; messages = []
    }

    func toggleListening(onStandaloneRecording: ((Data) async -> Void)? = nil) async {
        if listening { finishRecording(); return }
        guard !sending, !preparingRecording, onStandaloneRecording != nil || (connected && !busy) else { return }
        recordingError = nil
        preparingRecording = true
        defer { preparingRecording = false }
        guard await AVAudioApplication.requestRecordPermission() else {
            recordingError = PhoneCopy.text("Allow microphone access in iPhone Settings.", "Разрешите микрофон в настройках iPhone.")
            return
        }
        guard foreground else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("doppiko-phone-\(UUID().uuidString).m4a")
        do {
            try AVAudioSession.sharedInstance().setCategory(.record, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 24_000.0,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ]
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            recorder.prepareToRecord()
            guard recorder.record(forDuration: Self.maximumRecordingSeconds) else {
                throw LinkError.recordingUnavailable
            }
            standaloneVoiceHandler = onStandaloneRecording
            audioRecorder = recorder; recordingURL = url; listening = true; recordingSeconds = 0
            requestError = nil
            microphoneLevel = 0
            recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let recorder = self.audioRecorder else { return }
                    self.recordingSeconds = recorder.currentTime
                    recorder.updateMeters()
                    let measured = CGFloat(max(0, min(1, (recorder.averagePower(forChannel: 0) + 55) / 55)))
                    self.microphoneLevel += (measured - self.microphoneLevel) * 0.55
                    if !recorder.isRecording || recorder.currentTime >= Self.maximumRecordingSeconds - 0.1 { self.finishRecording() }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            try? AVAudioSession.sharedInstance().setActive(false)
            recordingError = PhoneCopy.text("Couldn't start recording: ", "Не удалось начать запись: ") + error.localizedDescription
        }
    }

    private func finishRecording() {
        guard let recorder = audioRecorder, let url = recordingURL else { return }
        let deliver = standaloneVoiceHandler
        standaloneVoiceHandler = nil
        let duration = min(Self.maximumRecordingSeconds, max(recordingSeconds, recorder.currentTime))
        recorder.stop(); audioRecorder = nil; recordingURL = nil; listening = false
        recordingTimer?.invalidate(); recordingTimer = nil
        recordingSeconds = duration
        microphoneLevel = 0
        try? AVAudioSession.sharedInstance().setActive(false)
        guard duration >= 0.25 else {
            try? FileManager.default.removeItem(at: url)
            recordingError = PhoneCopy.text("Recording was too short", "Запись слишком короткая")
            return
        }
        do {
            let data = try Data(contentsOf: url)
            try? FileManager.default.removeItem(at: url)
            guard data.count <= 8_000_000 else {
                recordingError = PhoneCopy.text("Recording is too large · try a shorter request", "Запись слишком большая · попробуйте короче")
                return
            }
            sending = true
            Task {
                if let deliver {
                    defer { sending = false }
                    await deliver(data)
                } else { await sendVoice(data, duration: duration) }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            recordingError = PhoneCopy.text("Couldn't read the recording", "Не удалось прочитать запись")
        }
    }

    func cancelRecording() {
        guard listening || audioRecorder != nil else { return }
        standaloneVoiceHandler = nil
        audioRecorder?.stop(); audioRecorder = nil
        recordingTimer?.invalidate(); recordingTimer = nil
        if let recordingURL { try? FileManager.default.removeItem(at: recordingURL) }
        recordingURL = nil; listening = false; recordingSeconds = 0; microphoneLevel = 0
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    private func sendVoice(_ data: Data, duration: TimeInterval) async {
        defer { sending = false }
        requestError = nil
        guard paired, !busy else {
            requestError = PhoneCopy.text("Doppiko is busy or disconnected", "Doppiko занят или отключён")
            return
        }
        sending = true
        status = PhoneCopy.text("Sending recording to Mac…", "Отправляю запись на Mac…")
        do {
            let onMac = replyOnMac
            let older = Set(messages.map(\.id))
            let result = try await exchange(["action": "voice", "audio": data.base64EncodedString(),
                                             "duration": String(duration), "speaker": onMac ? "mac" : "phone"])
            if result["ok"] as? Bool == true {
                waitingForPhoneSpeech = onMac ? nil : .init(baseline: older, expires: Date().addingTimeInterval(86_400))
            }
            await refresh()
            if result["ok"] as? Bool != true {
                requestError = result["error"] as? String ?? PhoneCopy.text("Voice request was not accepted", "Голосовой запрос не принят")
            }
        } catch {
            requestError = PhoneCopy.text("Connection interrupted · checking the Mac link", "Соединение прервано · восстанавливаю связь с Mac")
            await recoverTransport()
        }
    }

    private func pollState() async {
        while !Task.isCancelled, paired, foreground || busy || waitingForPhoneSpeech != nil {
            if foreground && screenVisible && supportsScreenFrames && connected && Date().timeIntervalSince(lastStateSync) < 0.65 {
                await refreshFrame()
            } else {
                await refresh()
            }
            try? await Task.sleep(for: .milliseconds(screenVisible ? 90 : 450))
        }
    }

    private func refreshFrame() async {
        do {
            let reply = try await exchange(["action": "screen_frame"])
            guard !Task.isCancelled else { return }
            guard reply["ok"] as? Bool == true else {
                supportsScreenFrames = false
                return
            }
            applyScreen(reply)
        } catch {
            if !Task.isCancelled { await recoverTransport() }
        }
    }

    private func startPolling() {
        polling?.cancel()
        polling = Task { await self.pollState() }
    }

    private func refresh() async {
        guard paired else { return }
        do {
            let value = try await exchange(["action": "state", "screen": foreground && screenVisible ? "1" : "0"], timeoutSeconds: 4)
            guard value["ok"] as? Bool == true else {
                throw LinkError.rejected(value["error"] as? String ?? PhoneCopy.text("Pairing with Mac was lost", "Потеряно сопряжение с Mac"))
            }
            lastStateSync = Date()
            supportsScreenFrames = value["screenFrames"] as? Bool ?? false
            let blocker = (value["controlBlocker"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if controlBlocker != blocker { controlBlocker = blocker }
            supportsSilentControl = value["controlResume"] as? Bool == true
            if !controlStateKnown { controlStateKnown = true }
            restoreControlIfNeeded()
            speechVoice = value["speechVoice"] as? String ?? "marin"
            if let history = value["chats"] as? [[String: String]], let selection = value["chatID"] as? String {
                supportsHistory = true
                chatID = selection
                let formatter = ISO8601DateFormatter()
                let updated: [Chat] = history.compactMap {
                    guard let id = $0["id"], let title = $0["title"] else { return nil }
                    return Chat(id: id, title: title, date: $0["date"].flatMap { formatter.date(from: $0) })
                }
                if chats != updated { chats = updated }
            }
            busy = value["busy"] as? Bool ?? busy
            if let error = value["error"] as? String, !error.isEmpty { requestError = error }
            if !listening, !sending, let label = value["status"] as? String, !label.isEmpty { status = label }
            streaming = value["streaming"] as? String ?? ""
            transcriptPreview = value["transcript"] as? String ?? ""
            if let raw = value["messages"] as? [[String: String]] {
                messages = raw.compactMap { item in
                    guard let id = item["id"], let role = item["role"], let text = item["text"] else { return nil }
                    return Message(id: id, role: role, text: text)
                }
            }
            if let pending = waitingForPhoneSpeech {
                if pending.expires < Date() {
                    waitingForPhoneSpeech = nil
                } else if !busy, let reply = messages.last, reply.role == "assistant",
                          !pending.baseline.contains(reply.id), messages.contains(where: { $0.role == "user" && !pending.baseline.contains($0.id) }) {
                    if (value["error"] as? String ?? "").isEmpty { spokenReply = reply }
                    else { waitingForPhoneSpeech = nil }
                }
            }
            applyScreen(value)
        } catch {
            guard !Task.isCancelled else { return }
            status = PhoneCopy.text("Mac connection interrupted · reconnecting", "Соединение с Mac прервано · переподключаемся")
            connected = false
            await recoverTransport()
        }
    }

    private func applyScreen(_ reply: [String: Any]) {
        func point(_ name: String) -> CGPoint? {
            guard let raw = reply[name] as? [String: Double], let x = raw["x"], let y = raw["y"],
                  (0...1).contains(x), (0...1).contains(y) else { return nil }
            return CGPoint(x: x, y: y)
        }
        let available = reply["screenAvailable"] as? Bool == true
        if screenAvailable != available { screenAvailable = available }
        if screenVisible && !available { screen = nil }
        if let encoded = reply["screen"] as? String, let data = Data(base64Encoded: encoded) {
            screen = UIImage(data: data)
        }
        let mac = point("macPointer")
        let ai = point("assistantPointer")
        if macPointer != mac { macPointer = mac }
        if assistantPointer != ai { assistantPointer = ai }
    }

    private func recoverTransport() async {
        guard autoReconnectEnabled, foreground, !connecting, !Task.isCancelled else { return }
        connected = false
        controlStateKnown = false
        controlBlocker = nil
        manualError = nil
        resetManual()
        connection?.cancel(); connection = nil
        if let endpoint = lastEndpoint ?? savedEndpoint {
            await resume(endpoint)
        }
    }

    private func serviceName(_ result: NWBrowser.Result) -> String {
        if case let .service(name, _, _, _) = result.endpoint { return name }
        return result.endpoint.debugDescription
    }

    private func exchange(_ object: [String: String], timeoutSeconds: Double = 15) async throws -> [String: Any] {
        guard let connection else { throw LinkError.disconnected }
        await acquireExchange()
        defer { releaseExchange() }
        guard self.connection === connection, !Task.isCancelled else { throw LinkError.disconnected }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(timeoutSeconds)) } catch { return }
            connection.cancel()
        }
        defer { timeout.cancel() }
        var request = try JSONSerialization.data(withJSONObject: object)
        request.append(10)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: request, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
        var buffer = Data()
        while buffer.count < 8_000_000 {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: LinkError.disconnected) }
                }
            }
            buffer.append(chunk)
            if let newline = buffer.firstIndex(of: 10) {
                let line = buffer.prefix(upTo: newline)
                guard let json = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                    throw LinkError.invalidResponse
                }
                return json
            }
        }
        throw LinkError.invalidResponse
    }

    private func acquireExchange() async {
        if !exchangeInProgress { exchangeInProgress = true; return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exchangeWaiters.append(continuation)
        }
    }

    private func releaseExchange() {
        if exchangeWaiters.isEmpty { exchangeInProgress = false }
        else { exchangeWaiters.removeFirst().resume() }
    }

    enum LinkError: LocalizedError {
        case disconnected, busy, invalidResponse, recordingUnavailable
        case rejected(String)
        var errorDescription: String? {
            switch self {
            case .disconnected: PhoneCopy.text("No connection to Mac", "Нет соединения с Mac")
            case .busy: PhoneCopy.text("Connection is busy", "Подключение занято")
            case .invalidResponse: PhoneCopy.text("Mac sent an invalid response", "Mac прислал некорректный ответ")
            case .recordingUnavailable: PhoneCopy.text("Recording could not start", "Запись не запустилась")
            case .rejected(let reason): reason
            }
        }
    }
}

private func controlKey(_ local: Curve25519.KeyAgreement.PrivateKey, _ remote: Data,
                        transcript: Data) throws -> SymmetricKey {
    let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote)
    return try local.sharedSecretFromKeyAgreement(with: peer)
        .hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
                                sharedInfo: Data("Doppiko manual control v1".utf8), outputByteCount: 32)
}

private func controlCode(_ key: SymmetricKey) -> String {
    let code = HMAC<SHA256>.authenticationCode(for: Data("compare".utf8), using: key)
    let value = code.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    return String(format: "%06d", value % 1_000_000)
}
