import AppKit
import Foundation
import Network
import Darwin
import Security
import ApplicationServices
import CryptoKit

/// Companion transport over the LAN or an authenticated private VPN.
/// A short-lived code bootstraps the persistent per-phone session.
@MainActor
final class MacPhoneBridge: ObservableObject {
    @Published private(set) var pairingCode = ""
    @Published private(set) var pairingPromptVisible = false
    @Published private(set) var pairingSecondsRemaining = 0
    @Published private(set) var isRunning = false
    @Published private(set) var port: UInt16?
    static let companionPort = NWEndpoint.Port(integerLiteral: 47629)

    var localAddresses: [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var addresses: [String] = []
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = item.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == AF_INET,
                  entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("utun") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                addresses.append(String(cString: host))
            }
        }
        return Set(addresses).sorted()
    }

    private struct ControlSession {
        let id = UUID()
        let owner: ObjectIdentifier
        let commitment: Data
        let exchange = Curve25519.KeyAgreement.PrivateKey()
        var secret: SymmetricKey?
        var sequence = 0
        var verified = false
        var expires = Date().addingTimeInterval(35)
    }

    private static let trustedControlKey = "doppiko.phone.trusted-control-public-key"
    @Published private(set) var hasTrustedController = UserDefaults.standard.data(forKey: trustedControlKey) != nil
    private var control: ControlSession?

    func forgetTrustedController() {
        UserDefaults.standard.removeObject(forKey: Self.trustedControlKey)
        hasTrustedController = false
        endControl()
    }
    private var controlWatchdog: Timer?
    private var dragPoint: CGPoint?
    private var lastPhonePointer: CGPoint?

    private var controlBlocker: String? {
        if DesktopPermissions.screenLocked { return "locked" }
        if !AXIsProcessTrusted() { return "accessibility" }
        if !DesktopPermissions.screenGranted { return "screen_permission" }
        if !model.computerEnabled || !model.screenEnabled { return "disabled" }
        return nil
    }

    private var controlAllowed: Bool {
        controlBlocker == nil
    }

    private func postMouse(_ type: CGEventType, _ point: CGPoint) {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    private func releaseDrag() {
        if let point = dragPoint { postMouse(.leftMouseUp, point) }
        dragPoint = nil
    }

    private func endControl() {
        releaseDrag()
        control = nil
        lastPhonePointer = nil
        controlWatchdog?.invalidate()
        controlWatchdog = nil
    }

    private func handleControl(_ action: String, request: [String: Any], id: ObjectIdentifier) -> [String: Any] {
        if let blocker = controlBlocker {
            return ["ok": false, "controlBlocker": blocker]
        }
        let denied: [String: Any] = ["ok": false, "error": model.ui("The control session is unavailable. Choose Take control to reconnect.", "Сеанс недоступен. Нажмите «Взять управление», чтобы подключиться снова.")]
        if action == "control_begin" {
            guard let value = request["commitment"] as? String,
                  let commitment = Data(base64Encoded: value), commitment.count == 32 else { return denied }
            if let existing = control {
                guard existing.owner == id || existing.expires <= Date() else {
                    return ["ok": false, "controlRetry": true]
                }
                endControl()
            }
            let session = ControlSession(owner: id, commitment: commitment)
            control = session
            controlWatchdog = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let current = self.control else { return }
                    if current.expires <= Date() || !self.controlAllowed { self.endControl() }
                }
            }
            return ["ok": true, "key": session.exchange.publicKey.rawRepresentation.base64EncodedString()]
        }
        guard var session = control, session.owner == id, session.expires > Date() else { return denied }
        if action == "control_reveal" {
            guard session.secret == nil,
                  let value = request["key"] as? String, let mobile = Data(base64Encoded: value),
                  Data(SHA256.hash(data: mobile)) == session.commitment,
                  let key = try? controlKey(session.exchange, mobile, transcript: mobile + session.exchange.publicKey.rawRepresentation) else { return denied }
            let signingBytes = (request["identity"] as? String).flatMap { Data(base64Encoded: $0) }
            let signature = (request["signature"] as? String).flatMap { Data(base64Encoded: $0) }
            let transcript = Data("Doppiko control identity v1".utf8) + mobile + session.exchange.publicKey.rawRepresentation
            let signedIdentity: Data? = {
                guard let signingBytes, let signature,
                      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: signingBytes),
                      publicKey.isValidSignature(signature, for: transcript) else { return nil }
                return signingBytes
            }()
            session.secret = key
            if let signedIdentity, signedIdentity == UserDefaults.standard.data(forKey: Self.trustedControlKey) {
                session.verified = true
                session.expires = Date().addingTimeInterval(4)
                control = session
                return ["ok": true]
            }
            if request["silent"] as? String == "1" {
                endControl()
                return ["ok": false, "controlApprovalRequired": true]
            }
            guard let window = NSApp.keyWindow, window.isVisible, window.attachedSheet == nil else {
                endControl()
                return denied
            }
            control = session
            let identity = session.id
            let alert = NSAlert()
            alert.messageText = model.ui("Allow control from iPhone?", "Разрешить управление с iPhone?")
            alert.informativeText = model.ui("Compare this code with the code on your iPhone: ", "Сравните этот код с кодом на iPhone: ") + controlCode(key)
            alert.addButton(withTitle: model.ui("Allow", "Разрешить"))
            alert.addButton(withTitle: model.ui("Cancel", "Отмена"))
            alert.beginSheetModal(for: window) { [weak self] choice in
                Task { @MainActor in
                    guard let self, self.control?.id == identity else { return }
                    if choice == .alertFirstButtonReturn {
                        if let signedIdentity {
                            UserDefaults.standard.set(signedIdentity, forKey: Self.trustedControlKey)
                            self.hasTrustedController = true
                        }
                        self.control?.verified = true
                        self.control?.expires = Date().addingTimeInterval(4)
                    } else { self.endControl() }
                }
            }
            return ["ok": true]
        }
        guard let key = session.secret, let value = request["event"] as? String, value.utf8.count < 8192,
              let data = Data(base64Encoded: value), let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key),
              let input = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let sequence = input["seq"] as? Int, sequence > session.sequence,
              let kind = input["kind"] as? String else { return denied }
        session.sequence = sequence
        control = session
        if kind == "end" { endControl(); return ["ok": true] }
        guard session.verified else { return ["ok": true, "ready": false] }
        control?.expires = Date().addingTimeInterval(4)
        let paused = model.isAgentRunning
        if paused { releaseDrag() }
        let accepted = kind == "ping" || kind == "release" || !paused
        let applied = accepted && applyManualInput(kind, input)
        return ["ok": true, "ready": true, "paused": paused, "applied": applied]
    }

    private func applyManualInput(_ kind: String, _ input: [String: Any]) -> Bool {
        if kind == "ping" { return true }
        if kind == "release" { releaseDrag(); return true }
        if kind == "text", let text = input["text"] as? String, (1...512).contains(text.utf16.count) {
            for character in text {
                let units = Array(String(character).utf16)
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                    event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    event?.post(tap: .cghidEventTap)
                }
            }
            return true
        }
        if kind == "key", let name = input["text"] as? String {
            let codes: [String: CGKeyCode] = ["return": 36, "delete": 51, "escape": 53, "tab": 48,
                                               "left": 123, "right": 124, "down": 125, "up": 126]
            guard let code = codes[name] else { return false }
            for down in [true, false] {
                CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
            }
            return true
        }
        guard let x = input["x"] as? Double, let y = input["y"] as? Double,
              (0...1).contains(x), (0...1).contains(y) else { return false }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let point = CGPoint(x: bounds.minX + x * (bounds.width - 1), y: bounds.minY + y * (bounds.height - 1))
        switch kind {
        case "move", "hold", "click", "scroll": break
        default: return false
        }
        lastPhonePointer = point
        switch kind {
        case "move":
            if dragPoint != nil { postMouse(.leftMouseDragged, point); dragPoint = point }
            else { postMouse(.mouseMoved, point) }
        case "hold":
            if dragPoint == nil {
                postMouse(.mouseMoved, point); postMouse(.leftMouseDown, point); dragPoint = point
            }
        case "click":
            releaseDrag(); postMouse(.mouseMoved, point); postMouse(.leftMouseDown, point); postMouse(.leftMouseUp, point)
        case "scroll":
            guard let delta = input["delta"] as? Double, delta.isFinite else { return false }
            postMouse(.mouseMoved, point)
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                    wheel1: Int32(min(160, max(-160, delta))), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        default: return false
        }
        return true
    }

    private let model: AppModel
    private var listener: NWListener?
    private var peers: [ObjectIdentifier: NWConnection] = [:]
    private var paired = Set<ObjectIdentifier>()
    private var buffers: [ObjectIdentifier: Data] = [:]
    private var failedPairings: [ObjectIdentifier: Int] = [:]
    private var lastScreenData: [ObjectIdentifier: Data] = [:]
    private var globalPairingFailures = 0
    private var pairingLockedUntil: Date?
    private var pairingExpiresAt: Date?
    private var pairingTimer: Timer?

    init(model: AppModel) {
        self.model = model
        model.willTakeDesktopInput = { [weak self] in self?.releaseDrag() }
    }

    private func addScreen(_ snapshot: DesktopSnapshot?, to response: inout [String: Any], for id: ObjectIdentifier) {
        response["screenAvailable"] = snapshot != nil
        guard let snapshot else { lastScreenData.removeValue(forKey: id); return }
        if snapshot.jpegData != lastScreenData[id] {
            lastScreenData[id] = snapshot.jpegData
            response["screen"] = snapshot.jpegData.base64EncodedString()
        }
        let x = snapshot.cursor.x / CGFloat(snapshot.width)
        let y = snapshot.cursor.y / CGFloat(snapshot.height)
        if (0...1).contains(x), (0...1).contains(y) {
            let bounds = snapshot.displayBounds
            let global = CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
            if let lastPhonePointer, hypot(global.x - lastPhonePointer.x, global.y - lastPhonePointer.y) < 3 {
                // The phone already draws this position from immediate touch input.
            } else {
                response["macPointer"] = ["x": x, "y": y]
            }
        }
        if let tip = model.phoneAssistantPointer, snapshot.displayBounds.contains(tip) {
            let bounds = snapshot.displayBounds
            response["assistantPointer"] = ["x": (tip.x - bounds.minX) / bounds.width,
                                            "y": (tip.y - bounds.minY) / bounds.height]
        }
    }

    func start() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let listener = try NWListener(using: parameters, on: Self.companionPort)
            listener.service = NWListener.Service(name: Host.current().localizedName ?? "Doppiko Mac",
                                                  type: "_doppiko._tcp")
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated { self?.accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, self.listener === listener else { return }
                    self.isRunning = state == .ready
                    self.port = self.isRunning ? listener?.port?.rawValue : nil
                    if case .failed = state { self.stop() }
                }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            model.lastError = "Phone connection unavailable: " + error.localizedDescription
        }
    }

    func beginPairing() {
        pairingCode = String(format: "%06d", Int.random(in: 0...999_999))
        pairingExpiresAt = Date().addingTimeInterval(90)
        pairingPromptVisible = true
        pairingSecondsRemaining = 90
        pairingTimer?.invalidate()
        pairingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let expiry = self.pairingExpiresAt else { return }
                self.pairingSecondsRemaining = max(0, Int(ceil(expiry.timeIntervalSinceNow)))
                if self.pairingSecondsRemaining == 0 { self.endPairingPrompt() }
            }
        }
    }

    func endPairingPrompt() {
        pairingTimer?.invalidate(); pairingTimer = nil
        pairingPromptVisible = false
        pairingExpiresAt = nil
        pairingCode = ""
        pairingSecondsRemaining = 0
    }

    private func saveToken(_ token: String, for clientID: String) -> Bool {
        let service = "app.doppiko.phone.peer"
        let account = clientID as CFString
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private func token(for clientID: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "app.doppiko.phone.peer",
                                    kSecAttrAccount as String: clientID,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func stop() {
        endControl()
        listener?.cancel(); listener = nil
        for connection in peers.values { connection.cancel() }
        peers.removeAll(); paired.removeAll(); buffers.removeAll()
        failedPairings.removeAll(); lastScreenData.removeAll()
        endPairingPrompt()
        isRunning = false
        port = nil
    }

    private func accept(_ connection: NWConnection) {
        guard peers.count < 3 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        peers[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let connection else { return }
            switch state {
            case .failed, .cancelled:
                MainActor.assumeIsolated {
                let id = ObjectIdentifier(connection)
                if self?.control?.owner == id { self?.endControl() }
                self?.peers.removeValue(forKey: id); self?.paired.remove(id); self?.buffers.removeValue(forKey: id)
                self?.failedPairings.removeValue(forKey: id); self?.lastScreenData.removeValue(forKey: id)
                }
            default:
                break
            }
        }
        connection.start(queue: .main)
        receive(connection)
    }

    private func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self, weak connection] data, _, complete, error in
            guard let self, let connection else { return }
            Task { @MainActor in
                let id = ObjectIdentifier(connection)
                if let data { self.buffers[id, default: Data()].append(data) }
                if let error { self.respond(["ok": false, "error": error.localizedDescription], to: connection); return }
                var buffer = self.buffers[id, default: Data()]
                guard buffer.count <= 11_000_000 || buffer.contains(10) else {
                    self.respond(["ok": false, "error": "Request too large"], to: connection)
                    connection.cancel()
                    return
                }
                while let newline = buffer.firstIndex(of: 10) {
                    let line = buffer.prefix(upTo: newline)
                    buffer.removeSubrange(...newline)
                    self.handle(Data(line), from: connection)
                }
                self.buffers[id] = buffer
                if complete { connection.cancel() } else { self.receive(connection) }
            }
        }
    }

    private func handle(_ data: Data, from connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        guard data.count <= 11_000_000,
              let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = request["action"] as? String else {
            respond(["ok": false, "error": "Invalid request"], to: connection); return
        }
        if action == "pair" {
            if let pairingLockedUntil, pairingLockedUntil > Date() {
                respond(["ok": false, "error": "Too many pairing attempts. Rotate the code in Mac settings."], to: connection)
                connection.cancel(); return
            }
            guard let expiry = pairingExpiresAt, expiry > Date(),
                  let code = request["code"] as? String, code == pairingCode,
                  let clientID = request["clientID"] as? String,
                  (16...80).contains(clientID.count) else {
                let attempts = (failedPairings[id] ?? 0) + 1
                failedPairings[id] = attempts
                globalPairingFailures += 1
                respond(["ok": false, "error": "Pairing code expired or incorrect"], to: connection)
                if globalPairingFailures >= 12 { pairingLockedUntil = Date().addingTimeInterval(60) }
                if attempts >= 5 { connection.cancel() }
                return
            }
            failedPairings[id] = 0
            globalPairingFailures = 0
            let credential = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            guard saveToken(credential, for: clientID) else {
                respond(["ok": false, "error": "Could not save trusted device"], to: connection); return
            }
            paired.insert(id)
            endPairingPrompt()
            respond(["ok": true, "name": Host.current().localizedName ?? "Doppiko Mac",
                     "clientID": clientID, "token": credential], to: connection); return
        }
        if action == "beginPairing" {
            beginPairing()
            respond(["ok": true, "name": Host.current().localizedName ?? "Doppiko Mac"], to: connection)
            return
        }
        if action == "resume" {
            guard let clientID = request["clientID"] as? String,
                  let supplied = request["token"] as? String,
                  let saved = token(for: clientID), supplied == saved else {
                respond(["ok": false, "error": "This phone is not paired"], to: connection); return
            }
            paired.insert(id)
            respond(["ok": true, "name": Host.current().localizedName ?? "Doppiko Mac"], to: connection); return
        }
        guard paired.contains(id) else { respond(["ok": false, "error": "Pair first"], to: connection); return }
        switch action {
        case "control_begin", "control_reveal", "control_event":
            respond(handleControl(action, request: request, id: id), to: connection)
        case "send":
            guard let text = request["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= 4_000 else { respond(["ok": false, "error": "Empty or oversized request"], to: connection); return }
            guard !model.isBusy else { respond(["ok": false, "error": model.ui("Doppiko is already working", "Doppiko уже выполняет задачу")], to: connection); return }
            let accepted = model.sendPhoneText(text, playOnMac: request["speaker"] as? String != "phone")
            respond(["ok": accepted, "error": accepted ? "" : model.lastError ?? ""], to: connection)
        case "voice":
            guard !model.isBusy,
                  let encoded = request["audio"] as? String,
                  let audio = Data(base64Encoded: encoded), audio.count <= 8_000_000,
                  let duration = Double(request["duration"] as? String ?? ""), duration >= 0.25, duration <= 600 else {
                respond(["ok": false, "error": model.ui("Voice request is invalid or Doppiko is busy", "Голосовая запись некорректна или Doppiko занят")], to: connection); return
            }
            let accepted = model.receivePhoneRecording(VoiceRecording(data: audio, duration: duration, fileName: "phone-utterance.m4a"), playOnMac: request["speaker"] as? String != "phone")
            respond(["ok": accepted, "error": model.lastError ?? ""], to: connection)
        case "stop":
            model.stop()
            respond(["ok": true], to: connection)
        case "open_chat", "new_chat":
            guard !model.isBusy else {
                respond(["ok": false, "error": model.ui("Wait for the current task to finish.", "Дождитесь завершения задачи.")], to: connection)
                return
            }
            if action == "open_chat" {
                guard let raw = request["id"], let chatID = UUID(uuidString: raw as? String ?? ""),
                      let session = model.sessions.first(where: { $0.id == chatID }) else {
                    respond(["ok": false, "error": model.ui("Chat unavailable", "Чат недоступен")], to: connection)
                    return
                }
                model.openSession(session, showCompanion: false)
            } else {
                model.newConversation(showCompanion: false)
                model.page = .home
            }
            respond(["ok": true], to: connection)
        case "screen_frame":
            var response: [String: Any] = ["ok": true]
            addScreen(model.capturePhoneScreen(primary: control?.owner == id), to: &response, for: id)
            respond(response, to: connection)
        case "state":
            let messages = model.messages.suffix(40).map { ["id": $0.id.uuidString, "role": $0.role.rawValue, "text": $0.text] }
            var response: [String: Any] = ["ok": true, "screenFrames": true, "busy": model.isBusy, "status": model.taskDetail,
                                            "streaming": model.streamingReply, "messages": messages,
                                            "transcript": model.transcriptPreview, "speechVoice": model.profile.voice,
                                            "controlBlocker": controlBlocker ?? "", "controlResume": true, "error": model.lastError ?? ""]
            let image = (request["screen"] as? String) == "0" ? nil : model.capturePhoneScreen(primary: control?.owner == id)
            addScreen(image, to: &response, for: id)
            let dateFormatter = ISO8601DateFormatter()
            response["chats"] = model.sessions.map {
                ["id": $0.id.uuidString, "title": $0.title, "date": dateFormatter.string(from: $0.date)]
            }
            response["chatID"] = model.currentConversationID?.uuidString ?? ""
            respond(response, to: connection)
        default: respond(["ok": false, "error": "Unknown action"], to: connection)
        }
    }

    private func respond(_ value: [String: Any], to connection: NWConnection) {
        guard var data = try? JSONSerialization.data(withJSONObject: value) else { return }
        data.append(10)
        connection.send(content: data, completion: .contentProcessed { _ in })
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
