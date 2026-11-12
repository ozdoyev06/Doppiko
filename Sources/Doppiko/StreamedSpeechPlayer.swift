import Foundation
import AVFoundation

/// Output-only player for OpenAI's mono, 24 kHz, signed little-endian PCM16.
/// It never installs an input tap or accesses the microphone.
@MainActor
final class StreamedSpeechPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var graphConnected = false
    private var generation = UUID()
    private var pendingBuffers = 0
    private var prebufferedFrames: AVAudioFrameCount = 0
    private var playbackStarted = false
    private var danglingByte: UInt8?
    private let prebufferFrames: AVAudioFrameCount = 1_920 // 80 ms; short replies start with the first small chunk.
    private(set) var isStarted = false
    var isReadyToPlay: Bool { isStarted && engine.isRunning }
    var onPlaybackStarted: (() -> Void)?
    /// Preserved after finish/stop so callers cannot replay already streamed
    /// speech through a second player. Reset only when beginning a new stream.
    private(set) var receivedAudio = false

    func begin() throws {
        stop()
        receivedAudio = false
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 24_000, channels: 1, interleaved: false) else {
            throw StreamedSpeechError.format
        }
        if !graphConnected {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            graphConnected = true
        }
        engine.prepare()
        do {
            try engine.start()
            isStarted = true
        } catch {
            stop()
            throw error
        }
    }

    func appendPCM(_ data: Data) {
        guard isStarted, !data.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 24_000, channels: 1, interleaved: false) else { return }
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
        let token = generation
        pendingBuffers += 1
        receivedAudio = true
        prebufferedFrames += buffer.frameLength
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            // AVAudioPlayerNode invokes completions off the main actor. Never
            // stop/reset the engine on its realtime callback thread.
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
            }
        }
        if !playbackStarted && prebufferedFrames >= prebufferFrames {
            node.play()
            playbackStarted = true
            onPlaybackStarted?()
        }
    }

    /// Call after the provider's response.done. Completion counts actual played
    /// buffers; AVAudioPlayerNode.isPlaying stays true after its queue drains.
    func finish() async throws {
        let token = generation
        guard isStarted, receivedAudio else { throw StreamedSpeechError.empty }
        if !playbackStarted {
            node.play() // A short clip may never reach the initial prebuffer.
            playbackStarted = true
            onPlaybackStarted?()
        }
        let deadline = Date().addingTimeInterval(45)
        do {
            while pendingBuffers > 0 {
                try Task.checkCancellation()
                guard generation == token, isStarted else { throw CancellationError() }
                guard engine.isRunning else { throw StreamedSpeechError.outputStopped }
                guard Date() < deadline else { throw StreamedSpeechError.timeout }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            stop()
        } catch {
            // A cancelled older stream must not stop a newer one.
            if generation == token { stop() }
            throw error
        }
    }

    func stop() {
        generation = UUID()
        if graphConnected { node.stop() }
        engine.stop()
        if graphConnected { node.reset() }
        pendingBuffers = 0
        prebufferedFrames = 0
        playbackStarted = false
        danglingByte = nil
        isStarted = false
        onPlaybackStarted = nil
    }
}

private enum StreamedSpeechError: LocalizedError {
    case format, empty, timeout, outputStopped
    var errorDescription: String? {
        switch self {
        case .format: return "Не удалось подготовить звук."
        case .empty: return "OpenAI не вернул звук."
        case .timeout: return "Воспроизведение заняло слишком долго и остановлено."
        case .outputStopped: return "Звуковое устройство отключилось."
        }
    }
}
