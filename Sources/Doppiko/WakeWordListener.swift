import AppKit
import AVFoundation
import Combine
import Speech

enum WakeWordListeningState: String { case stopped, armed, listening, unavailable }
enum WakeWordRecognitionBackend: String { case onDeviceSpeech, systemCommands, localKeyword }
enum WakeWordSpeechAuthorizationPlan: Equatable { case systemCommands, request, onDevice, denied }

enum WakeWordError: LocalizedError {
    case microphonePermission, recognitionPermission, localRecognitionUnavailable, audioUnavailable, audioInterrupted, audioNoData, inputLimit
    var isRetryable: Bool {
        switch self {
        case .audioUnavailable, .audioInterrupted, .audioNoData: return true
        default: return false
        }
    }
    var errorDescription: String? {
        switch self {
        case .microphonePermission: return "Allow microphone access before enabling voice activation."
        case .recognitionPermission: return "Allow Speech Recognition for Doppiko in macOS Privacy & Security, then retry voice activation."
        case .localRecognitionUnavailable: return "Local voice activation is unavailable on this Mac. Use the keyboard shortcut."
        case .audioUnavailable: return "Voice activation could not start the selected microphone."
        case .audioInterrupted: return "Voice activation stopped because the audio input changed or was interrupted."
        case .audioNoData: return "The microphone opened but supplied no audio for voice activation. Check the input device and try again."
        case .inputLimit: return "The voice command reached the 8 MB audio limit. Try a shorter command."
        }
    }
}

/// Explicitly enabled, local-only wake recognition. OpenAI transcription,
/// history, screen capture and budgeting remain owned by AppModel.
@MainActor
final class WakeWordListener: NSObject, ObservableObject, NSSpeechRecognizerDelegate {
    @Published private(set) var state: WakeWordListeningState = .stopped
    @Published private(set) var level: Double = 0
    @Published private(set) var status = "Voice activation is off"
    private(set) var backend: WakeWordRecognitionBackend?
    var isArmed: Bool { state == .armed }
    var isRecordingCommand: Bool { state == .listening }
    var acceptLocalSpeechInterruption: (() -> Bool)?
    var acceptInterruption: ((String) -> Bool)?
    var onWake: (() -> Void)?
    var onRecording: ((Bool) -> Void)?
    var onCommand: ((VoiceRecording) -> Void)?
    var onSilence: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var onAudioReady: (() -> Void)?
    private(set) var lastFailure: WakeWordError?
    private var diagnostics: [String: Any] = [:]
    var diagnosticValues: [String: Any] {
        var result = diagnostics
        result["state"] = state.rawValue
        result["activeBackend"] = backend?.rawValue ?? "none"
        result["retryable"] = lastFailure?.isRetryable ?? false
        if backend == .localKeyword || diagnostics["localKeyword"] != nil {
            result["localKeyword"] = localKeyword.diagnostics
        }
        return result
    }

    private var engine: AVAudioEngine?
    private var legacy: NSSpeechRecognizer?
    private var speechRecognizer: SFSpeechRecognizer?
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var speechTask: SFSpeechRecognitionTask?
    private let localKeyword = LocalKeywordDetector()
    private var configurationObserver: NSObjectProtocol?
    private var generation = UUID()
    private var policy = WakeWordPolicy()
    // Keep the worker's bounded request plus its complete three-second source
    // window, so a slow Intel decode preserves the original first phoneme.
    private var ring = WakeAudioRing(duration: WakeWordPolicy.preRollDuration)
    private var commandPCM = Data()
    private var commandStartedAt: TimeInterval = 0
    private var lastSFWordEnd: TimeInterval = 0
    private var lastLocalNameEnd: TimeInterval = 0
    private var startupWatchdog: Task<Void, Never>?
    private var receivedAudio = false
    private static var authorizationRequest: Task<SFSpeechRecognizerAuthorizationStatus, Never>?

    /// Region variants such as ru-KZ must use an actually supported same-language
    /// locale, rather than silently falling back to a different dictation language.
    nonisolated static func recognitionLocale(_ requested: String, supported: [String]) -> String {
        func normalized(_ value: String) -> String { value.replacingOccurrences(of: "_", with: "-").lowercased() }
        let canonical = normalized(requested)
        if let exact = supported.first(where: { normalized($0) == canonical }) { return exact }
        let language = canonical.split(separator: "-").first.map(String.init) ?? canonical
        let standard = language == "ru" ? "ru-ru" : (language == "en" ? "en-us" : "")
        if let preferred = supported.first(where: { normalized($0) == standard }) { return preferred }
        return supported.sorted().first(where: { normalized($0).split(separator: "-").first.map(String.init) == language }) ?? requested
    }

    /// Metadata only. This does not request permission, capture audio, start
    /// recognition, or download assets.
    static func supportsOnDeviceRecognition(locale: Locale) -> Bool {
        let resolved = recognitionLocale(locale.identifier, supported: SFSpeechRecognizer.supportedLocales().map(\.identifier))
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: resolved)) else { return false }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    nonisolated static func isInputInterruption(running: Bool, oldRate: Double, oldChannels: UInt32,
                                               newRate: Double, newChannels: UInt32) -> Bool {
        !running || !newRate.isFinite || newRate <= 0 || newChannels == 0
            || oldRate != newRate || oldChannels != newChannels
    }

    nonisolated static func speechAuthorizationPlan(onDeviceSupported: Bool,
                                                    status: SFSpeechRecognizerAuthorizationStatus) -> WakeWordSpeechAuthorizationPlan {
        guard onDeviceSupported else { return .systemCommands }
        switch status {
        case .notDetermined: return .request
        case .authorized: return .onDevice
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        if let pending = authorizationRequest { return await pending.value }
        // A disable/re-enable while the system prompt is open shares one
        // request. Cancelling a listener never starts another permission prompt.
        let pending = Task<SFSpeechRecognizerAuthorizationStatus, Never> { @MainActor in
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { result in continuation.resume(returning: result) }
            }
        }
        authorizationRequest = pending
        let result = await pending.value
        authorizationRequest = nil
        return result
    }

    func start(locale: Locale) async throws {
        stop()
        lastFailure = nil
        receivedAudio = false
        let resolved = Self.recognitionLocale(locale.identifier, supported: SFSpeechRecognizer.supportedLocales().map(\.identifier))
        diagnostics = ["stage": "microphone_permission", "requestedLocale": locale.identifier,
                       "recognitionLocale": resolved, "bufferCount": 0, "wakeCount": 0]
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw record(.microphonePermission, stage: "microphone_permission")
        }
        try Task.checkCancellation()
        let token = generation
        policy = .init(); ring = .init(duration: WakeWordPolicy.preRollDuration); commandPCM = Data(); lastSFWordEnd = 0; lastLocalNameEnd = 0

        let localRecognizer = SFSpeechRecognizer(locale: Locale(identifier: resolved))
        let onDeviceSupported = localRecognizer?.supportsOnDeviceRecognition ?? false
        diagnostics["onDeviceSupported"] = onDeviceSupported
        diagnostics["speechAvailable"] = localRecognizer?.isAvailable ?? false
        var authorization = SFSpeechRecognizer.authorizationStatus()
        diagnostics["speechAuthorization"] = authorization.rawValue
        if Self.speechAuthorizationPlan(onDeviceSupported: onDeviceSupported, status: authorization) == .request {
            diagnostics["stage"] = "speech_permission"
            authorization = await Self.requestSpeechAuthorization()
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            diagnostics["speechAuthorization"] = authorization.rawValue
        }
        if Self.speechAuthorizationPlan(onDeviceSupported: onDeviceSupported, status: authorization) == .denied {
            throw record(.recognitionPermission, stage: "speech_permission")
        }
        if onDeviceSupported, localRecognizer?.isAvailable != true {
            throw record(.localRecognitionUnavailable, stage: "local_recognizer")
        }
        // Never clear requiresOnDeviceRecognition to work around missing assets.
        if let recognizer = localRecognizer, onDeviceSupported, authorization == .authorized {
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.contextualStrings = WakeWordPolicy.names
            speechRecognizer = recognizer; speechRequest = request; backend = .onDeviceSpeech
            speechTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    if let result { self.receive(result, token: token) }
                    if let error, self.generation == token {
                        self.recordUnderlying(error)
                        self.fail(.localRecognitionUnavailable)
                    }
                }
            }
        } else if let recognizer = NSSpeechRecognizer() {
            recognizer.commands = WakeWordPolicy.names
            recognizer.listensInForegroundOnly = false
            recognizer.blocksOtherRecognizers = false
            recognizer.displayedCommandsTitle = "Doppiko"
            recognizer.delegate = self
            legacy = recognizer; backend = .systemCommands
        } else {
            diagnostics["stage"] = "local_keyword_start"
            localKeyword.onStatus = { [weak self] message in
                guard let self, self.generation == token else { return }
                self.status = message
            }
            localKeyword.onObservation = { [weak self] observation in
                guard let self, self.generation == token else { return }
                self.receive(observation)
            }
            localKeyword.onFailure = { [weak self] error in
                guard let self, self.generation == token else { return }
                self.failLocalKeyword(error)
            }
            do {
                try await localKeyword.start(language: resolved)
                try Task.checkCancellation()
                guard generation == token else { throw CancellationError() }
                backend = .localKeyword
                diagnostics["localKeyword"] = localKeyword.diagnostics
            } catch {
                localKeyword.pause()
                if error is CancellationError { throw error }
                diagnostics["localKeyword"] = localKeyword.diagnostics
                recordUnderlying(error)
                _ = record(.localRecognitionUnavailable, stage: "local_keyword_start")
                throw error
            }
        }

        // Select/start the recognizer and complete any model download before
        // opening the microphone graph. Bluetooth devices may change during
        // that await; never install a tap with an earlier device's format.
        let audio = AVAudioEngine()
        let node = audio.inputNode
        try? node.setVoiceProcessingEnabled(true)
        let format = node.outputFormat(forBus: 0)
        diagnostics["inputSampleRate"] = format.sampleRate
        diagnostics["inputChannels"] = format.channelCount
        guard format.sampleRate > 0, format.channelCount > 0,
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(WakeWordPolicy.sampleRate), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: output) else {
            stop()
            throw record(.audioUnavailable, stage: "input_format")
        }
        let request = speechRequest
        let inbox = WakeAudioInbox()
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request?.append(buffer)
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * output.sampleRate / format.sampleRate) + 32)
            guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
            var provided = false
            var error: NSError?
            let conversion = converter.convert(to: converted, error: &error) { _, inputStatus in
                if provided { inputStatus.pointee = .noDataNow; return nil }
                provided = true; inputStatus.pointee = .haveData; return buffer
            }
            var chunk: WakeAudioChunk?
            if conversion != .error, error == nil, converted.frameLength > 0, let samples = converted.int16ChannelData?[0] {
                let count = Int(converted.frameLength)
                var squared = 0.0
                for index in 0..<count { let sample = Double(samples[index]) / 32768; squared += sample * sample }
                let rms = sqrt(squared / Double(count))
                chunk = .init(pcm: Data(bytes: samples, count: count * 2), dbFS: 20 * log10(max(0.00001, rms)))
            }
            if inbox.offer(chunk, failed: conversion == .error || error != nil) {
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    let batch = inbox.take()
                    if batch.failed { self.fail(.audioInterrupted); return }
                    for chunk in batch.chunks {
                        guard self.generation == token else { return }
                        self.receive(chunk)
                    }
                }
            }
        }
        engine = audio
        diagnostics["selectedBackend"] = backend?.rawValue ?? "none"
        diagnostics["stage"] = "audio_start"
        do {
            audio.prepare()
            try audio.start()
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            state = .armed
            diagnostics["stage"] = "waiting_for_audio"
            status = "Say Doppiko to check voice activation"
            legacy?.startListening()
            startupWatchdog = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                guard let self, self.generation == token, !self.receivedAudio else { return }
                self.fail(.audioNoData)
            }
            configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                object: audio, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.generation == token else { return }
                        // A benign startup notification must not permanently
                        // disable a still-running, unchanged microphone graph.
                        if audio.isRunning {
                            let current = audio.inputNode.outputFormat(forBus: 0)
                            if !Self.isInputInterruption(running: true, oldRate: format.sampleRate, oldChannels: format.channelCount,
                                                         newRate: current.sampleRate, newChannels: current.channelCount) { return }
                        }
                        self.fail(.audioInterrupted)
                    }
                }
        } catch {
            recordUnderlying(error)
            stop()
            if error is CancellationError { throw error }
            throw record(.audioUnavailable, stage: "audio_start")
        }
    }

    /// Quietly releases both local recognition and input. Call before manual
    /// PTT, generated speech, lock/sleep, task work, or changing preferences.
    func stop() {
        generation = UUID()
        startupWatchdog?.cancel(); startupWatchdog = nil
        legacy?.delegate = nil; legacy?.stopListening(); legacy = nil
        localKeyword.pause()
        speechTask?.cancel(); speechTask = nil
        speechRequest?.endAudio(); speechRequest = nil; speechRecognizer = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver); self.configurationObserver = nil }
        if let engine { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        engine = nil
        let wasRecording = isRecordingCommand
        state = .stopped; level = 0; status = "Voice activation is off"
        backend = nil; commandPCM = Data(); ring = .init(duration: WakeWordPolicy.preRollDuration); policy = .init()
        if wasRecording { onRecording?(false) }
    }

    /// Disabling voice activation or quitting can release the cached worker.
    /// Ordinary PTT/task pauses keep its model loaded for quick rearming.
    func releaseLocalRecognition() {
        if backend == .localKeyword { stop() }
        localKeyword.shutdown()
    }

    /// The mic/send control can finish a wake command before the pause timer.
    /// A wake-only interaction remains quiet and never reaches transcription.
    func finishCommandNow() {
        guard isRecordingCommand else { return }
        guard policy.hasCommandSpeech, backend == .systemCommands || policy.hasCommandWords else {
            stop(); onSilence?(); return
        }
        completeCommand()
    }

    func speechRecognizer(_ sender: NSSpeechRecognizer, didRecognizeCommand command: String) {
        guard sender === legacy, isArmed, WakeWordPolicy.isWakeName(command) else { return }
        beginCommand(wakeEnd: ring.endTime, legacy: true)
    }

    private func receive(_ result: SFSpeechRecognitionResult, token: UUID) {
        let segments = result.bestTranscription.segments
        if isArmed, let wake = segments.last(where: { WakeWordPolicy.isWakeName($0.substring) }) {
            lastSFWordEnd = wake.timestamp + wake.duration
            beginCommand(wakeEnd: lastSFWordEnd, captureStart: max(0, wake.timestamp - 0.1), legacy: false)
        }
        if isArmed, segments.count >= 2 {
            let recent = segments.suffix(2)
            if let first = recent.first, let last = recent.last,
               ring.endTime - (last.timestamp + last.duration) < 1.1,
               ring.containsAudio(since: max(0, first.timestamp - 0.15)),
               acceptInterruption?(recent.map(\.substring).joined(separator: " ")) == true {
                lastSFWordEnd = first.timestamp
                beginCommand(wakeEnd: first.timestamp, captureStart: max(0, first.timestamp - 0.15), legacy: false)
                policy.markCommandWords()
            }
        }
        guard isRecordingCommand else { return }
        if segments.contains(where: { $0.timestamp >= lastSFWordEnd - 0.02 && !WakeWordPolicy.isWakeName($0.substring)
            && $0.substring.unicodeScalars.contains(where: CharacterSet.letters.contains) }) {
            policy.markCommandWords()
        }
    }

    private func receive(_ observation: LocalKeywordObservation) {
        guard backend == .localKeyword, isArmed || isRecordingCommand else { return }
        diagnostics["localKeyword"] = localKeyword.diagnostics
        if isArmed, observation.activationConfirmed, let end = observation.keywordEndTime {
            // A result older than the retained original audio cannot safely
            // start a command. Never upload a truncated prefix instead.
            let captureStart = max(0, (observation.keywordStartTime ?? end - 1.25) - 0.1)
            guard ring.containsAudio(since: captureStart), end <= ring.endTime + 0.02 else {
                diagnostics["staleLocalDetections"] = (diagnostics["staleLocalDetections"] as? Int ?? 0) + 1
                return
            }
            lastLocalNameEnd = min(end, ring.endTime)
            beginCommand(wakeEnd: lastLocalNameEnd, captureStart: captureStart, legacy: false)
        }
        if isArmed, observation.hasWords, let start = observation.lastWordStartTime,
           ring.containsAudio(since: max(0, start - 0.35)), ring.endTime - start < 1.5,
           acceptLocalSpeechInterruption?() == true {
            lastLocalNameEnd = start
            beginCommand(wakeEnd: start, captureStart: max(0, start - 0.35), legacy: false)
            policy.markCommandWords()
        }
        guard isRecordingCommand else { return }
        if observation.hasWords,
           WakeWordPolicy.wordsFollowWake(lastWordStart: observation.lastWordStartTime,
                                          speechEnd: observation.speechEndTime, wakeEnd: lastLocalNameEnd) {
            policy.markCommandWords()
        }
        // Until word confirmation, later windows distinguish a real delayed
        // command from a trailing wake syllable. Then no more local decoding
        // is needed; the original recording is still sent only to OpenAI.
        if policy.hasCommandWords { localKeyword.pause() }
    }

    private func beginCommand(wakeEnd: TimeInterval, captureStart: TimeInterval? = nil, legacy isLegacy: Bool) {
        guard isArmed else { return }
        let now = ring.endTime
        let requestedStart = max(0, isLegacy ? now - 1.25 : captureStart ?? wakeEnd - 1.35)
        guard isLegacy || ring.containsAudio(since: requestedStart) else { return }
        diagnostics["wakeCount"] = (diagnostics["wakeCount"] as? Int ?? 0) + 1
        diagnostics["wakeVerified"] = true
        diagnostics["stage"] = "command_capture"
        // Legacy recognizers expose no timestamps; retain a short pre-roll but
        // require new speech after their callback to reject a wake-only call.
        // Keep the complete name and command together. Cutting at a decoder's
        // approximate name end can clip the first command phoneme or leave a
        // name fragment that the semantic transcription cannot identify.
        commandStartedAt = requestedStart
        commandPCM = ring.pcm(since: commandStartedAt)
        policy.begin(wakeTime: wakeEnd, deliveredAt: now, requiresFreshSpeech: isLegacy, requiresWords: !isLegacy)
        if !isLegacy {
            // SF callbacks can arrive after the command's leading words. The
            // matching audio already exists in the ring; replay its VAD state
            // as well as preserving its samples for the eventual upload.
            for entry in ring.chunks(since: wakeEnd) {
                policy.observeBufferedAudio(dbFS: entry.chunk.dbFS, endingAt: entry.endingAt,
                                            duration: entry.chunk.duration)
            }
        }
        state = .listening; status = "Listening"
        let token = generation
        onWake?()
        // The owner may reject a wake during cooldown, shutdown, or a
        // permission change. Do not publish ready after that cancellation.
        guard generation == token, isRecordingCommand else { return }
        onRecording?(true)
    }

    private func receive(_ chunk: WakeAudioChunk) {
        guard state == .armed || state == .listening else { return }
        diagnostics["bufferCount"] = min(1_000_000, (diagnostics["bufferCount"] as? Int ?? 0) + 1)
        if !receivedAudio {
            receivedAudio = true
            startupWatchdog?.cancel(); startupWatchdog = nil
            diagnostics["stage"] = "waiting_for_name"
            let token = generation
            onAudioReady?()
            guard generation == token, state == .armed || state == .listening else { return }
        }
        ring.append(chunk)
        if isRecordingCommand { commandPCM.append(chunk.pcm) }
        if backend == .localKeyword, isArmed || !policy.hasCommandWords { localKeyword.append(chunk) }
        let nextLevel = min(1, max(0, (chunk.dbFS + 55) / 55))
        if isRecordingCommand { level = level * 0.65 + nextLevel * 0.35 }
        let decision = policy.observe(dbFS: chunk.dbFS, endingAt: ring.endTime, duration: chunk.duration,
                                      pcmBytes: commandPCM.count,
                                      awaitingCommandWords: backend == .localKeyword && localKeyword.isProcessing)
        switch decision {
        case .none: break
        case .quietCancel:
            stop(); onSilence?()
        case .inputLimit:
            fail(.inputLimit)
        case .submit:
            completeCommand()
        }
    }

    private func completeCommand() {
        let pcm = commandPCM
        let duration = Double(pcm.count) / Double(WakeWordPolicy.sampleRate * 2)
        guard duration > 0.2, pcm.count <= WakeWordPolicy.maximumPCMBytes else { stop(); onSilence?(); return }
        let prepared = VoicePCMConditioning.prepare(pcm, sampleRate: Double(WakeWordPolicy.sampleRate))
        diagnostics.merge(prepared.diagnostics) { _, newest in newest }
        guard prepared.decision.isValid, prepared.decision.hasSignal else { stop(); onSilence?(); return }
        let recording = VoiceRecording(data: WakeWordPolicy.wav(pcm: prepared.pcm), duration: duration, fileName: "doppiko-command.wav")
        stop(); onCommand?(recording)
    }

    private func fail(_ error: WakeWordError) {
        stop(); _ = record(error, stage: diagnostics["stage"] as? String ?? "recognition")
        state = .unavailable; status = error.localizedDescription
        onFailure?(error.localizedDescription)
    }

    private func failLocalKeyword(_ error: LocalKeywordError) {
        stop()
        let classification: WakeWordError
        switch error {
        case .helperUnavailable, .helperTimedOut: classification = .audioInterrupted
        default: classification = .localRecognitionUnavailable
        }
        _ = record(classification, stage: "local_keyword_worker")
        diagnostics["localKeyword"] = localKeyword.diagnostics
        state = .unavailable; status = error.localizedDescription
        onFailure?(status)
    }

    @discardableResult private func record(_ error: WakeWordError, stage: String) -> WakeWordError {
        lastFailure = error
        diagnostics["stage"] = stage
        diagnostics["failure"] = String(describing: error)
        return error
    }

    private func recordUnderlying(_ error: Error) {
        let value = error as NSError
        diagnostics["errorDomain"] = value.domain
        diagnostics["errorCode"] = value.code
    }
}

/// One main-actor drain at a time; a blocked UI cannot grow an unbounded queue
/// of audio Tasks. Overflow cancels instead of uploading truncated audio.
private final class WakeAudioInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [WakeAudioChunk] = []
    private var pending = false
    private var failed = false
    func offer(_ chunk: WakeAudioChunk?, failed: Bool) -> Bool {
        lock.withLock {
            self.failed = self.failed || failed
            if let chunk {
                if chunks.count < 64 { chunks.append(chunk) } else { self.failed = true }
            }
            guard !pending else { return false }
            pending = true; return true
        }
    }
    func take() -> (chunks: [WakeAudioChunk], failed: Bool) {
        lock.withLock {
            let result = (chunks, failed)
            chunks = []; failed = false; pending = false
            return result
        }
    }
}
