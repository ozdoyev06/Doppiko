import AppKit
import Foundation
import Network
import Darwin

/// Same-network companion transport. Requests are authenticated with a rotating
/// six digit code shown in Doppiko Settings and are never sent to a cloud relay.
@MainActor
final class MacPhoneBridge: ObservableObject {
    @Published private(set) var pairingCode = String(format: "%06d", Int.random(in: 0...999_999))
    @Published private(set) var isRunning = false
    @Published private(set) var port: UInt16?
    var localAddresses: [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var addresses: [String] = []
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = item.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == AF_INET,
                  entry.ifa_flags & UInt32(IFF_UP) != 0,
                  String(cString: entry.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                addresses.append(String(cString: host))
            }
        }
        return addresses.sorted()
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

    init(model: AppModel) { self.model = model }

    func start() {
        guard listener == nil else { return }
        do {
            let listener = try NWListener(using: .tcp, on: .any)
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

    func rotateCode() {
        pairingCode = String(format: "%06d", Int.random(in: 0...999_999))
        paired.removeAll(); globalPairingFailures = 0; pairingLockedUntil = nil
    }

    func stop() {
        listener?.cancel(); listener = nil
        for connection in peers.values { connection.cancel() }
        peers.removeAll(); paired.removeAll(); buffers.removeAll()
        failedPairings.removeAll(); lastScreenData.removeAll()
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
            guard request["code"] as? String == pairingCode else {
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
            paired.insert(id)
            pairingCode = String(format: "%06d", Int.random(in: 0...999_999))
            respond(["ok": true, "name": Host.current().localizedName ?? "Doppiko Mac"], to: connection); return
        }
        guard paired.contains(id) else { respond(["ok": false, "error": "Pair first"], to: connection); return }
        switch action {
        case "send":
            guard let text = request["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= 4_000 else { respond(["ok": false, "error": "Empty or oversized request"], to: connection); return }
            guard !model.isBusy else { respond(["ok": false, "error": model.ui("Doppiko is already working", "Doppiko уже выполняет задачу")], to: connection); return }
            let accepted = model.sendPhoneText(text)
            respond(["ok": accepted, "error": accepted ? "" : model.lastError ?? ""], to: connection)
        case "voice":
            guard !model.isBusy,
                  let encoded = request["audio"] as? String,
                  let audio = Data(base64Encoded: encoded), audio.count <= 8_000_000,
                  let duration = Double(request["duration"] as? String ?? ""), duration >= 0.25, duration <= 600 else {
                respond(["ok": false, "error": model.ui("Voice request is invalid or Doppiko is busy", "Голосовая запись некорректна или Doppiko занят")], to: connection); return
            }
            let accepted = model.receivePhoneRecording(VoiceRecording(data: audio, duration: duration, fileName: "phone-utterance.m4a"))
            respond(["ok": accepted, "error": model.lastError ?? ""], to: connection)
        case "stop":
            model.stop()
            respond(["ok": true], to: connection)
        case "state":
            let image = (request["screen"] as? String) == "0" ? nil : model.capturePhoneScreen()
            let screenChanged = image.map { $0 != lastScreenData[id] } ?? false
            if screenChanged, let image { lastScreenData[id] = image }
            if image == nil { lastScreenData.removeValue(forKey: id) }
            let messages = model.messages.suffix(40).map { ["id": $0.id.uuidString, "role": $0.role.rawValue, "text": $0.text] }
            var response: [String: Any] = ["ok": true, "busy": model.isBusy, "status": model.taskDetail,
                                            "streaming": model.streamingReply, "messages": messages,
                                            "screenAvailable": image != nil, "transcript": model.transcriptPreview,
                                            "error": model.lastError ?? ""]
            if screenChanged, let image { response["screen"] = image.base64EncodedString() }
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
