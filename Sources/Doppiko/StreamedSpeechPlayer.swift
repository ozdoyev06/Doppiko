import AppKit
import AVFoundation
import Foundation

@MainActor
protocol StreamedSpeechOutput: AnyObject {
    var isReadyToPlay: Bool { get }
    var receivedAudio: Bool { get }
    var onPlaybackStarted: (() -> Void)? { get set }
    var onUtterancePlaybackStarted: ((String) -> Void)? { get set }
    func begin() throws
    func appendPCM(_ data: Data, utterance: String?)
    func finish() async throws
    func stop()
}

extension StreamedSpeechOutput {
    func appendPCM(_ data: Data) { appendPCM(data, utterance: nil) }
}

/// Output-only player for OpenAI's mono, 24 kHz, signed little-endian PCM16.
/// It never creates an input node, installs an input tap, or opens a microphone.
@MainActor
final class StreamedSpeechPlayer: StreamedSpeechOutput {
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var sourceFormat: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var state = SpeechOutputState()
    private var pendingBuffers = 0
    private var prebufferedFrames: AVAudioFrameCount = 0
    private var playbackStarted = false
    private var danglingByte: UInt8?
    private var scheduledFrames: Int64 = 0
    private var captions = SpeechCaptionSchedule()
    private var captionTimer: Timer?
    private let prebufferFrames: AVAudioFrameCount = 1_920 // 80 ms.
    var isStarted: Bool { state.isStarted }
    var isReadyToPlay: Bool {
        guard state.isStarted, let engine, engine.isRunning else { return false }
        return SpeechOutputFormat(engine.outputNode.inputFormat(forBus: 0)).isUsable
    }
    var onPlaybackStarted: (() -> Void)?
    var onUtterancePlaybackStarted: ((String) -> Void)?
    /// Survives interruption/stop so callers cannot replay a paid response
    /// after some of its PCM has already been scheduled. Only begin resets it.
    var receivedAudio: Bool { state.receivedAudio }

    init() {
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.invalidateOutput(for: self.state.generation)
            }
        }
    }

    deinit {
        captionTimer?.invalidate()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
    }

    func begin() throws {
        stop()
        let token = state.beginAttempt()
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 24_000, channels: 1, interleaved: false) else {
            throw StreamedSpeechError.format
        }
        // A fresh graph prevents stale AudioUnit formats surviving a device
        // change or sleep. Keep the mixer-to-output format automatic so it
        // follows the selected hardware format rather than fixing it to24kHz.
        let output = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine = output
        node = player
        sourceFormat = format
        do {
            try requireOutputFormat(output)
            output.attach(player)
            output.connect(player, to: output.mainMixerNode, format: format)
            try requireOutputFormat(output)
            output.prepare()
            try requireOutputFormat(output)
            try output.start()
            guard state.activate(token, format: SpeechOutputFormat(output.outputNode.inputFormat(forBus: 0)),
                                 engineRunning: output.isRunning) else { throw StreamedSpeechError.format }
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: output, queue: nil
            ) { [weak self] _ in
                // Apple's notification runs on an internal dispatch queue.
                // Returning before main-actor teardown avoids a graph deadlock.
                Task { @MainActor [weak self] in self?.invalidateOutput(for: token) }
            }
        } catch {
            stop()
            throw error
        }
    }

    func appendPCM(_ data: Data, utterance: String? = nil) {
        guard state.isStarted, !data.isEmpty else { return }
        guard let engine, let node, let format = sourceFormat, engine.isRunning,
              SpeechOutputFormat(engine.outputNode.inputFormat(forBus: 0)).isUsable else {
            invalidateOutput(for: state.generation)
            return
        }
        var bytes = Data()
        if let byte = danglingByte { bytes.append(byte); danglingByte = nil }
        bytes.append(data)
        if bytes.count % 2 != 0 { danglingByte = bytes.removeLast() }
        let count = bytes.count / 2
        guard count > 0, count <= Int(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else { return }
        bytes.withUnsafeBytes { raw in
            let source = raw.bindMemory(to: UInt8.self)
            for index in 0..<count {
                let bits = UInt16(source[index * 2]) | (UInt16(source[index * 2 + 1]) << 8)
                samples[index] = Float(Int16(bitPattern: bits)) / 32_768
            }
        }
        buffer.frameLength = AVAudioFrameCount(count)
        let token = state.generation
        guard state.acceptBuffer(for: token) else { return }
        if let utterance { captions.enqueue(utterance, atFrame: scheduledFrames) }
        scheduledFrames += Int64(count)
        let bufferEnd = scheduledFrames
        pendingBuffers += 1
        if !playbackStarted {
            prebufferedFrames = min(prebufferFrames, prebufferedFrames + min(buffer.frameLength, prebufferFrames))
        }
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state.acceptsCallback(for: token) else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
                // If the render timeline was unavailable, the segment has now
                // definitely played. A caption can be late by this one buffer.
                self.publishCaptions(through: bufferEnd)
            }
        }
        if !playbackStarted && prebufferedFrames >= prebufferFrames {
            node.play()
            playbackStarted = true
            onPlaybackStarted?()
        }
        startCaptionTimerIfNeeded(token: token)
    }

    /// Completion counts buffers actually played, not AVAudioPlayerNode's
    /// persistent isPlaying flag. A route failure never replays streamed PCM.
    func finish() async throws {
        let token = state.generation
        guard state.isStarted, state.receivedAudio, let node else {
            throw state.wasInterrupted ? StreamedSpeechError.outputStopped : StreamedSpeechError.empty
        }
        if !playbackStarted {
            node.play()
            playbackStarted = true
            onPlaybackStarted?()
            startCaptionTimerIfNeeded(token: token)
        }
        let deadline = Date().addingTimeInterval(45)
        do {
            while pendingBuffers > 0 {
                try Task.checkCancellation()
                if state.generation == token && state.wasInterrupted { throw StreamedSpeechError.outputStopped }
                guard state.acceptsCallback(for: token) else { throw CancellationError() }
                guard engine?.isRunning == true else {
                    invalidateOutput(for: token)
                    throw StreamedSpeechError.outputStopped
                }
                guard Date() < deadline else { throw StreamedSpeechError.timeout }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            try Task.checkCancellation()
            if state.generation == token && state.wasInterrupted { throw StreamedSpeechError.outputStopped }
            guard state.acceptsCallback(for: token) else { throw CancellationError() }
            stop()
        } catch {
            // A cancelled older stream must never stop a newer one.
            if state.generation == token { stop() }
            throw error
        }
    }

    func stop() {
        state.stop()
        disposeGraph()
        clearQueue()
    }

    private func requireOutputFormat(_ output: AVAudioEngine) throws {
        guard SpeechOutputFormat(output.outputNode.inputFormat(forBus: 0)).isUsable else {
            throw StreamedSpeechError.format
        }
    }

    private func invalidateOutput(for token: UUID) {
        guard state.invalidate(for: token) else { return }
        disposeGraph()
        clearQueue()
    }

    private func disposeGraph() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        let oldEngine = engine
        let oldNode = node
        engine = nil
        node = nil
        sourceFormat = nil
        if let oldEngine, let oldNode, oldEngine.attachedNodes.contains(oldNode) {
            oldNode.stop()
            oldEngine.stop()
            oldNode.reset()
            oldEngine.detach(oldNode)
        } else {
            oldEngine?.stop()
        }
    }

    private func clearQueue() {
        captionTimer?.invalidate()
        captionTimer = nil
        scheduledFrames = 0
        captions = SpeechCaptionSchedule()
        pendingBuffers = 0
        prebufferedFrames = 0
        playbackStarted = false
        danglingByte = nil
        onPlaybackStarted = nil
        onUtterancePlaybackStarted = nil
    }

    private func startCaptionTimerIfNeeded(token: UUID) {
        guard !captions.isEmpty, captionTimer == nil else { return }
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state.acceptsCallback(for: token) else { return }
                guard self.playbackStarted, let node = self.node,
                      let render = node.lastRenderTime,
                      let time = node.playerTime(forNodeTime: render),
                      time.sampleRate.isFinite, time.sampleRate > 0 else { return }
                let frames = Double(time.sampleTime) * 24_000 / time.sampleRate
                guard frames.isFinite, frames >= 0, frames < Double(Int64.max) else { return }
                self.publishCaptions(through: Int64(frames))
            }
        }
        captionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func publishCaptions(through frame: Int64) {
        for caption in captions.takeReady(throughFrame: frame) { onUtterancePlaybackStarted?(caption) }
        if captions.isEmpty { captionTimer?.invalidate(); captionTimer = nil }
    }
}

/// Source PCM frame offsets, independent of hardware render rates. There are
/// at most two labels per spoken operation; repeated PCM chunks add no labels.
struct SpeechCaptionSchedule {
    private var pending: [(frame: Int64, text: String)] = []
    private var lastText: String?
    private var labels = 0
    var isEmpty: Bool { pending.isEmpty }
    mutating func enqueue(_ text: String, atFrame frame: Int64) {
        guard !text.isEmpty, text != lastText, labels < 2 else { return }
        pending.append((max(0, frame), String(text.prefix(320))))
        lastText = text
        labels += 1
    }
    mutating func takeReady(throughFrame frame: Int64) -> [String] {
        var result: [String] = []
        while let first = pending.first, first.frame <= frame {
            result.append(first.text)
            pending.removeFirst()
        }
        return result
    }
}

/// The exact hardware format guard used before graph preparation/start.
struct SpeechOutputFormat: Equatable {
    let sampleRate: Double
    let channels: UInt32
    init(sampleRate: Double, channels: UInt32) { self.sampleRate = sampleRate; self.channels = channels }
    init(_ format: AVAudioFormat) { self.init(sampleRate: format.sampleRate, channels: format.channelCount) }
    var isUsable: Bool { sampleRate.isFinite && sampleRate > 0 && channels > 0 }
}

/// Stream-lifetime policy, independent of audio hardware. Generation checks
/// reject late device notifications and buffer completions after a new begin.
struct SpeechOutputState {
    private(set) var generation = UUID()
    private(set) var isStarted = false
    private(set) var receivedAudio = false
    private(set) var wasInterrupted = false

    mutating func beginAttempt() -> UUID {
        generation = UUID()
        isStarted = false
        receivedAudio = false
        wasInterrupted = false
        return generation
    }
    mutating func activate(_ token: UUID, format: SpeechOutputFormat, engineRunning: Bool) -> Bool {
        guard generation == token, !wasInterrupted, format.isUsable, engineRunning else { return false }
        isStarted = true
        return true
    }
    mutating func acceptBuffer(for token: UUID) -> Bool {
        guard acceptsCallback(for: token) else { return false }
        receivedAudio = true
        return true
    }
    func acceptsCallback(for token: UUID) -> Bool { generation == token && isStarted }
    mutating func invalidate(for token: UUID) -> Bool {
        guard acceptsCallback(for: token) else { return false }
        isStarted = false
        wasInterrupted = true
        return true
    }
    mutating func stop() {
        generation = UUID()
        isStarted = false
        wasInterrupted = false
    }
}

enum StreamedSpeechError: LocalizedError {
    case format, empty, timeout, outputStopped
    var errorDescription: String? {
        switch self {
        case .format: return "The audio output isn't ready."
        case .empty: return "OpenAI returned no audio."
        case .timeout: return "Audio playback timed out."
        case .outputStopped: return "The audio output changed or disconnected."
        }
    }
}
