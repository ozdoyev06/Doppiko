import CryptoKit
import CoreFoundation
import Darwin
import Foundation

/// The local worker never returns arbitrary transcriptions. Only name/word
/// presence, source-sample offsets and fixed numeric diagnostics cross this pipe.
struct LocalKeywordObservation: Equatable {
    let recognized: Bool
    let activationConfirmed: Bool
    let keywordStartSample: Int64?
    let keywordEndSample: Int64?
    let hasCommandWords: Bool
    let hasWords: Bool
    let speechEndSample: Int64?
    let lastWordStartSample: Int64?
    let confidence: Double
    let computeMilliseconds: Double
    var keywordEndTime: TimeInterval? { keywordEndSample.map { Double($0) / 24_000 } }
    var keywordStartTime: TimeInterval? { keywordStartSample.map { Double($0) / 24_000 } }
    var speechEndTime: TimeInterval? { speechEndSample.map { Double($0) / 24_000 } }
    var lastWordStartTime: TimeInterval? { lastWordStartSample.map { Double($0) / 24_000 } }
}

enum LocalKeywordError: LocalizedError {
    case installationRequired, invalidModel, helperUnavailable, protocolFailure, helperTimedOut
    var errorDescription: String? {
        switch self {
        case .installationRequired: return "Install the local voice activation model before using Doppiko wake detection."
        case .invalidModel: return "The local voice activation model did not pass its integrity check. Reinstall the voice module."
        case .helperUnavailable: return "The local voice activation worker could not start. Retry voice activation."
        case .protocolFailure: return "The local voice activation worker returned an invalid response. Retry voice activation."
        case .helperTimedOut: return "The local voice activation worker took too long. Retry voice activation."
        }
    }
}

struct LocalKeywordFrame: Encodable {
    let id: String
    let sampleRate = 24_000
    let firstSample: Int64
    let pcm16: Data
    let isSpeechTail: Bool
    var endSample: Int64 { firstSample + Int64(pcm16.count / 2) }
    init(id: String, firstSample: Int64, pcm16: Data, isSpeechTail: Bool = false) {
        self.id = id; self.firstSample = firstSample; self.pcm16 = pcm16; self.isSpeechTail = isSpeechTail
    }
}

enum LocalKeywordProtocol {
    static let minimumConfidence = 0.75
    static let maximumRequestBytes = 512 * 1024
    static let maximumResponseBytes = 16 * 1024
    static let maximumSamples = 3 * 24_000

    static func encode(_ frame: LocalKeywordFrame) throws -> Data {
        guard !frame.pcm16.isEmpty, frame.pcm16.count.isMultiple(of: 2),
              frame.pcm16.count / 2 <= maximumSamples, frame.firstSample >= 0,
              frame.firstSample <= Int64.max - Int64(frame.pcm16.count / 2),
              UUID(uuidString: frame.id) != nil else { throw LocalKeywordError.protocolFailure }
        var bytes = try JSONEncoder().encode(frame)
        guard bytes.count < maximumRequestBytes else { throw LocalKeywordError.protocolFailure }
        bytes.append(10)
        return bytes
    }

    static func observation(_ object: [String: Any], for frame: LocalKeywordFrame) throws -> LocalKeywordObservation {
        guard object["event"] as? String == "result", object["id"] as? String == frame.id,
              object["sampleRate"] as? Int == frame.sampleRate,
              let recognized = object["recognized"] as? Bool,
              let commandWords = object["hasCommandWords"] as? Bool,
              let words = object["hasWords"] as? Bool,
              let confidence = object["confidence"] as? Double, confidence.isFinite, (0...1).contains(confidence),
              let elapsed = object["computeMs"] as? Double, elapsed.isFinite, elapsed >= 0, elapsed < 60_000 else {
            throw LocalKeywordError.protocolFailure
        }
        func sample(_ key: String) throws -> Int64? {
            guard let value = object[key], !(value is NSNull) else { return nil }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
                  number.doubleValue >= Double(frame.firstSample), number.doubleValue <= Double(frame.endSample) else {
                throw LocalKeywordError.protocolFailure
            }
            return number.int64Value
        }
        let keywordEnd = try sample("keywordEndSample"), speechEnd = try sample("speechEndSample")
        let keywordStart = try sample("keywordStartSample")
        let lastWordStart = try sample("lastWordStartSample")
        if recognized {
            guard let name = object["keyword"] as? String, WakeWordPolicy.isWakeName(name),
                  let keywordEnd, keywordEnd > frame.firstSample, confidence >= minimumConfidence else { throw LocalKeywordError.protocolFailure }
        }
        guard !commandWords || recognized else { throw LocalKeywordError.protocolFailure }
        guard keywordStart == nil || (recognized && keywordStart! < (keywordEnd ?? frame.firstSample)) else {
            throw LocalKeywordError.protocolFailure
        }
        guard !words || speechEnd != nil else { throw LocalKeywordError.protocolFailure }
        guard lastWordStart == nil || (words && lastWordStart! < (speechEnd ?? frame.firstSample)) else {
            throw LocalKeywordError.protocolFailure
        }
        return .init(recognized: recognized, activationConfirmed: recognized && (frame.isSpeechTail || commandWords),
                     keywordStartSample: keywordStart, keywordEndSample: keywordEnd, hasCommandWords: commandWords,
                     hasWords: words, speechEndSample: speechEnd, lastWordStartSample: lastWordStart, confidence: confidence,
                     computeMilliseconds: elapsed)
    }
}

/// VAD-gated, bounded overlapping windows. Silence schedules no inference.
/// A final quiet tail is sent once so a short name is not lost in an earlier
/// partial-word window. The original 24 kHz audio remains authoritative.
struct LocalKeywordWindowGate {
    private var ring = WakeAudioRing(duration: 3)
    private(set) var totalSamples: Int64 = 0
    private var lastRequestedSample: Int64 = 0
    private var lastVoicedSample: Int64 = 0
    private var voicedSamples = 0
    private var noiseFloor = -62.0
    private var tailSent = true

    mutating func append(_ chunk: WakeAudioChunk) -> LocalKeywordFrame? {
        guard !chunk.pcm.isEmpty, chunk.pcm.count.isMultiple(of: 2), chunk.dbFS.isFinite else { return nil }
        ring.append(chunk)
        let count = chunk.pcm.count / 2
        totalSamples += Int64(count)
        let threshold = max(-44, min(-28, noiseFloor + 12))
        let voiced = chunk.dbFS > threshold
        // Learn steady fan/room noise even if its initial level crossed the
        // voice threshold. Otherwise a constant hum could run ASR forever.
        noiseFloor = noiseFloor * 0.985 + max(-90, min(-25, chunk.dbFS)) * 0.015
        if voiced {
            voicedSamples += count
            lastVoicedSample = totalSamples
            tailSent = false
        }
        let regular = voiced && voicedSamples >= 14_400 && totalSamples - lastRequestedSample >= 18_000
        let tail = !voiced && !tailSent && voicedSamples >= 6_000 && totalSamples - lastVoicedSample >= 6_000
        guard regular || tail else { return nil }
        lastRequestedSample = totalSamples
        if tail { tailSent = true; voicedSamples = 0 }
        let pcm = ring.pcm(since: max(0, ring.endTime - 3))
        guard !pcm.isEmpty else { return nil }
        let bounded = Data(pcm.suffix(LocalKeywordProtocol.maximumSamples * 2))
        return .init(id: UUID().uuidString, firstSample: totalSamples - Int64(bounded.count / 2), pcm16: bounded, isSpeechTail: tail)
    }
}

struct LocalKeywordResources: Sendable {
    static let modelBytes = 32_152_673
    static let modelSHA256 = "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7"
    static let modelDownloadURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/f281eb45af861ab5e5297d23694b7d46e090c02c/ggml-tiny-q5_1.bin")!
    let helperURL: URL
    let modelURL: URL

    static var installed: LocalKeywordResources {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return .init(helperURL: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DoppikoWakeHelper"),
                     modelURL: support.appendingPathComponent("Doppiko/Voice/ggml-tiny-q5_1.bin"))
    }
    var appearsInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: helperURL.path)
            && FileManager.default.fileExists(atPath: modelURL.path)
    }

    func validateModel() throws {
        guard appearsInstalled else { throw LocalKeywordError.installationRequired }
        let descriptor = open(modelURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw LocalKeywordError.invalidModel }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              metadata.st_uid == getuid(), metadata.st_size == off_t(Self.modelBytes) else { throw LocalKeywordError.invalidModel }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw LocalKeywordError.invalidModel }
            if count == 0 { break }
            hasher.update(data: Data(buffer.prefix(count)))
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == Self.modelSHA256 else { throw LocalKeywordError.invalidModel }
    }
}

/// A readability notification means some bytes exist, not that a whole read
/// count can be filled. Foundation's counted read waits for that count or EOF.
/// Own a nonblocking duplicate so reads and closure are serialized and no
/// queued callback can accidentally consume a later reused file descriptor.
final class LocalKeywordPipeReader: @unchecked Sendable {
    enum Chunk { case bytes(Data), idle, ended }
    private let lock = NSLock()
    private var descriptor: Int32
    private var ended = false

    init(handle: FileHandle) throws {
        descriptor = dup(handle.fileDescriptor)
        guard descriptor >= 0 else { throw LocalKeywordError.helperUnavailable }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            Darwin.close(descriptor); descriptor = -1
            throw LocalKeywordError.helperUnavailable
        }
    }
    deinit { close() }
    func next() -> Chunk {
        lock.withLock {
            guard descriptor >= 0, !ended else { return .idle }
            var buffer = [UInt8](repeating: 0, count: 8_192)
            for _ in 0..<2 {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                if count > 0 { return .bytes(Data(buffer.prefix(count))) }
                if count < 0, errno == EINTR { continue }
                if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return .idle }
                ended = true
                return .ended
            }
            return .idle
        }
    }
    func close() {
        lock.withLock {
            if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 }
            ended = true
        }
    }
}

/// Transport timings contain no PCM, text or request identifiers. Keep the last
/// failed request after transport teardown so a native check can distinguish
/// pipe backpressure from a slow decode or a response-delivery problem.
final class LocalKeywordTransportMetrics: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: String?
    private var queuedAt: TimeInterval?
    private var writtenAt: TimeInterval?
    private var repliedAt: TimeInterval?
    private var timedOutAt: TimeInterval?
    private var lastReadAt: TimeInterval?
    private var lastReadBytes = 0
    private var requestBytes = 0

    func queued(id: String, bytes: Int, now: TimeInterval) {
        lock.withLock {
            requestID = id; requestBytes = bytes; queuedAt = now
            writtenAt = nil; repliedAt = nil; timedOutAt = nil
        }
    }
    func written(id: String, now: TimeInterval) {
        lock.withLock {
            guard requestID == id, timedOutAt == nil else { return }
            writtenAt = now
        }
    }
    func read(bytes: Int, now: TimeInterval) {
        lock.withLock { lastReadAt = now; lastReadBytes = bytes }
    }
    func replied(id: String, now: TimeInterval) {
        lock.withLock {
            guard requestID == id, timedOutAt == nil else { return }
            repliedAt = now
        }
    }
    func timedOut(id: String, now: TimeInterval) {
        lock.withLock {
            guard requestID == id, repliedAt == nil else { return }
            timedOutAt = now
        }
    }
    func diagnostics(now: TimeInterval) -> [String: Any] {
        lock.withLock {
            let phase: String
            if timedOutAt != nil { phase = writtenAt == nil ? "write_timed_out" : "reply_timed_out" }
            else if repliedAt != nil { phase = "replied" }
            else if queuedAt != nil { phase = writtenAt == nil ? "writing" : "waiting_for_reply" }
            else { phase = "idle" }
            var result: [String: Any] = ["transportPhase": phase, "lastRequestBytes": requestBytes,
                                      "lastPipeReadBytes": lastReadBytes]
            if let queuedAt {
                result["lastRequestElapsedMs"] = max(0, (timedOutAt ?? repliedAt ?? now) - queuedAt) * 1_000
                if let writtenAt { result["lastWriteMs"] = max(0, writtenAt - queuedAt) * 1_000 }
                if let repliedAt { result["lastResponseMs"] = max(0, repliedAt - queuedAt) * 1_000 }
            }
            if let lastReadAt { result["lastPipeReadAgeMs"] = max(0, now - lastReadAt) * 1_000 }
            return result
        }
    }
}

@MainActor
final class LocalKeywordDetector {
    /// Real CPU replies reached 9.6 s under concurrent local work on Intel Air.
    /// Keep a finite transport bound with room for normal scheduling variance.
    static let requestTimeout = WakeWordPolicy.maximumLocalInferenceDuration
    var onObservation: ((LocalKeywordObservation) -> Void)?
    var onFailure: ((LocalKeywordError) -> Void)?
    var onStatus: ((String) -> Void)?
    private let resources: LocalKeywordResources
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var pipeReader: LocalKeywordPipeReader?
    private let writer = DispatchQueue(label: "app.doppiko.local-keyword.write", qos: .userInitiated)
    private var outputBytes = Data()
    private var workerGeneration = UUID()
    private var activationGeneration = UUID()
    private var language: String?
    private var ready = false
    private var active = false
    private var readyWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var readyTimeout: Task<Void, Never>?
    private var replyTimeout: Task<Void, Never>?
    private var gate = LocalKeywordWindowGate()
    private var inFlight: (frame: LocalKeywordFrame, activation: UUID)?
    private var pending: LocalKeywordFrame?
    private var submitted = 0
    private var lastComputeMilliseconds: Double = 0
    private var lastFailureCode = "none"
    private let transportMetrics = LocalKeywordTransportMetrics()

    init(resources: LocalKeywordResources = .installed) { self.resources = resources }
    var isProcessing: Bool { inFlight != nil || pending != nil }
    var diagnostics: [String: Any] {
        var result: [String: Any] = ["installed": resources.appearsInstalled, "ready": ready, "active": active,
         "workerRunning": process?.isRunning ?? false, "windowsSubmitted": submitted,
         "lastComputeMs": lastComputeMilliseconds, "lastFailure": lastFailureCode,
         "inFlight": inFlight != nil, "pendingLatest": pending != nil]
        result.merge(transportMetrics.diagnostics(now: ProcessInfo.processInfo.systemUptime)) { _, next in next }
        return result
    }

    func start(language requested: String) async throws {
        pause()
        let token = activationGeneration
        let selected = requested.hasPrefix("ru") ? "ru" : "en"
        if process?.isRunning == true, language == selected, ready { active = true; return }
        if process?.isRunning != true || language != selected {
            shutdownTransport()
            let resources = resources
            onStatus?("Preparing offline voice activation")
            try await resources.ensureModel { [weak self] status in
                guard let self, self.activationGeneration == token else { return }
                self.onStatus?(status)
            }
            try Task.checkCancellation()
            guard activationGeneration == token else { throw CancellationError() }
            try launch(language: selected)
        }
        active = true
        try await waitUntilReady(activation: token)
        try Task.checkCancellation()
        guard activationGeneration == token else { throw CancellationError() }
    }

    func append(_ chunk: WakeAudioChunk) {
        guard active, ready, let frame = gate.append(chunk) else { return }
        if inFlight == nil { send(frame) }
        else { pending = frame }
    }

    /// Retain the loaded model between commands. An old response may drain,
    /// but can never activate the new listener generation or its pending audio.
    func pause() {
        activationGeneration = UUID()
        active = false
        gate = .init()
        pending = nil
        let waiters = Array(readyWaiters.values)
        readyWaiters.removeAll()
        for continuation in waiters { continuation.resume(throwing: CancellationError()) }
    }
    func shutdown() { pause(); shutdownTransport() }

    private func launch(language selected: String) throws {
        let child = Process(), stdin = Pipe(), stdout = Pipe()
        child.qualityOfService = .utility
        child.executableURL = resources.helperURL
        child.arguments = ["--model", resources.modelURL.path, "--language", selected]
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice
        // Only the duplicated stdin/stdout descriptors belong in the child.
        // A retained write end would otherwise prevent EOF on app shutdown.
        for handle in [stdin.fileHandleForReading, stdin.fileHandleForWriting,
                       stdout.fileHandleForReading, stdout.fileHandleForWriting] {
            let flags = fcntl(handle.fileDescriptor, F_GETFD)
            if flags >= 0 { _ = fcntl(handle.fileDescriptor, F_SETFD, flags | FD_CLOEXEC) }
        }
        let generation = UUID()
        workerGeneration = generation
        language = selected
        outputBytes = Data()
        ready = false
        let readHandle = stdout.fileHandleForReading
        let reader = try LocalKeywordPipeReader(handle: readHandle)
        pipeReader = reader
        readHandle.readabilityHandler = { [weak self, reader] _ in
            let bytes: Data
            switch reader.next() {
            case .bytes(let available): bytes = available
            case .idle: return
            case .ended: bytes = Data()
            }
            Task { @MainActor [weak self] in self?.receive(bytes, worker: generation) }
        }
        child.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.workerGeneration == generation else { return }
                self.fail(.helperUnavailable)
            }
        }
        do {
            try child.run()
            try? stdin.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
        }
        catch {
            readHandle.readabilityHandler = nil
            reader.close(); pipeReader = nil
            try? readHandle.close()
            throw LocalKeywordError.helperUnavailable
        }
        process = child
        input = stdin.fileHandleForWriting
        output = readHandle
        // Per-descriptor EPIPE handling; never change the app-wide signal policy.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        readyTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            guard let self, self.workerGeneration == generation, !self.ready else { return }
            self.fail(.helperTimedOut)
        }
    }

    private func waitUntilReady(activation: UUID) async throws {
        if ready { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard activationGeneration == activation, active else { continuation.resume(throwing: CancellationError()); return }
                if ready { continuation.resume() }
                else { readyWaiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.readyWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    private func receive(_ bytes: Data, worker: UUID) {
        guard workerGeneration == worker else { return }
        transportMetrics.read(bytes: bytes.count, now: ProcessInfo.processInfo.systemUptime)
        guard !bytes.isEmpty else { fail(.helperUnavailable); return }
        outputBytes.append(bytes)
        guard outputBytes.count <= LocalKeywordProtocol.maximumResponseBytes else { fail(.protocolFailure); return }
        while let newline = outputBytes.firstIndex(of: 10) {
            let line = Data(outputBytes[..<newline])
            outputBytes.removeSubrange(...newline)
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let event = object["event"] as? String else { fail(.protocolFailure); return }
            if event == "ready" {
                guard !ready, object["sampleRate"] as? Int == 16_000,
                      object["version"] as? String == "1.8.3", object["networkUsed"] as? Bool == false else { fail(.protocolFailure); return }
                ready = true
                readyTimeout?.cancel(); readyTimeout = nil
                let waiters = Array(readyWaiters.values)
                readyWaiters.removeAll()
                for continuation in waiters { continuation.resume() }
            } else if event == "result" {
                guard ready, let request = inFlight else { fail(.protocolFailure); return }
                do {
                    let observation = try LocalKeywordProtocol.observation(object, for: request.frame)
                    inFlight = nil
                    replyTimeout?.cancel(); replyTimeout = nil
                    lastComputeMilliseconds = observation.computeMilliseconds
                    transportMetrics.replied(id: request.frame.id, now: ProcessInfo.processInfo.systemUptime)
                    if active, activationGeneration == request.activation { onObservation?(observation) }
                    if active, let next = pending { pending = nil; send(next) }
                } catch { fail(.protocolFailure); return }
            } else if event == "error" {
                let codes: Set<String> = ["invalid_arguments", "frame_too_large", "invalid_frame", "invalid_pcm_length", "model_load_failed", "decode_failed"]
                let code = object["code"] as? String
                fail(.helperUnavailable, code: code.flatMap { codes.contains($0) ? $0 : nil })
                return
            } else { fail(.protocolFailure); return }
        }
    }

    private func send(_ frame: LocalKeywordFrame) {
        guard active, ready, inFlight == nil, let input else { return }
        let bytes: Data
        do { bytes = try LocalKeywordProtocol.encode(frame) }
        catch { fail(.protocolFailure); return }
        inFlight = (frame, activationGeneration)
        submitted += 1
        transportMetrics.queued(id: frame.id, bytes: bytes.count, now: ProcessInfo.processInfo.systemUptime)
        let worker = workerGeneration
        let requestID = frame.id
        let metrics = transportMetrics
        writer.async { [weak self] in
            do {
                try input.write(contentsOf: bytes)
                metrics.written(id: requestID, now: ProcessInfo.processInfo.systemUptime)
            }
            catch { Task { @MainActor [weak self] in
                guard let self, self.workerGeneration == worker else { return }
                self.fail(.helperUnavailable)
            } }
        }
        replyTimeout?.cancel()
        replyTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(Self.requestTimeout)) } catch { return }
            guard let self, self.workerGeneration == worker, self.inFlight?.frame.id == frame.id else { return }
            self.transportMetrics.timedOut(id: frame.id, now: ProcessInfo.processInfo.systemUptime)
            self.fail(.helperTimedOut)
        }
    }

    private func fail(_ error: LocalKeywordError, code: String? = nil) {
        let shouldNotify = ready && active
        lastFailureCode = code ?? String(describing: error)
        let waiters = Array(readyWaiters.values)
        readyWaiters.removeAll()
        shutdownTransport()
        for continuation in waiters { continuation.resume(throwing: error) }
        if shouldNotify { onFailure?(error) }
    }

    private func shutdownTransport() {
        workerGeneration = UUID()
        readyTimeout?.cancel(); readyTimeout = nil
        replyTimeout?.cancel(); replyTimeout = nil
        ready = false
        inFlight = nil
        pending = nil
        outputBytes = Data()
        if let process, process.isRunning { process.terminate() }
        output?.readabilityHandler = nil
        pipeReader?.close(); pipeReader = nil
        try? input?.close(); try? output?.close()
        input = nil; output = nil; process = nil
        language = nil
    }
}
