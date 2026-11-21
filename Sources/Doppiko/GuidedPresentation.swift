import AppKit
import AVFoundation
import Foundation
import ImageIO

/// Coordinates and images come from the very frame on which the model based its explanation.
struct GuideStop {
    let point: CGPoint                 // global Quartz points
    let subject: CGRect                // global Quartz points
    let imageRects: [CGRect]           // full screenshot pixels, top-left origin
    let title: String
    let detail: String
    let say: String
    var publicArticle: String?
}

struct GuidePlan {
    let stops: [GuideStop]
    let image: CGImage
    let concludes: Bool

    static func isNarratedPointSequence(_ action: [String: Any]) -> Bool {
        let rows = leaves(action)
        return (1...8).contains(rows.count) && rows.allSatisfy {
            (($0["type"] ?? $0["action"]) as? String)?.lowercased() == "point"
                && !(($0["say"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// The API can emit sibling function calls for the same unchanged frame. They share the
    /// presentation clock, but the transport still receives an output for every original call ID.
    static func combinedCall(_ calls: [AIToolCall]) -> AIToolCall? {
        guard calls.count > 1, let last = calls.last,
              calls.allSatisfy({ $0.name == "desktop_action" && isNarratedPointSequence($0.arguments) }) else { return nil }
        let points = calls.flatMap { leaves($0.arguments) }
        guard points.count <= 8 else { return nil }
        return AIToolCall(name: "desktop_action", arguments: ["action": "batch", "actions": points,
            "concludes_explanation": last.arguments["concludes_explanation"] as? Bool == true], callID: last.callID)
    }

    private static func leaves(_ action: [String: Any]) -> [[String: Any]] {
        ((action["type"] ?? action["action"]) as? String)?.lowercased() == "batch"
            ? action["actions"] as? [[String: Any]] ?? [] : [action]
    }

    init(action: [String: Any], snapshot: DesktopSnapshot, allowPublicPhotos: Bool = false) throws {
        guard Self.isNarratedPointSequence(action) else { throw DesktopError.invalidAction("A presentation requires a spoken point for each subject.") }
        guard let source = CGImageSourceCreateWithData(snapshot.jpegData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == snapshot.width, image.height == snapshot.height else { throw DesktopError.captureFailed }
        self.image = image
        concludes = action["concludes_explanation"] as? Bool == true
        let frame = CGRect(x: 0, y: 0, width: snapshot.width, height: snapshot.height)
        func number(_ object: Any?) -> CGFloat? {
            guard let n = object as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
            return CGFloat(n.doubleValue)
        }
        func crop(_ row: [String: Any]) throws -> CGRect {
            guard let x = number(row["x"]), let y = number(row["y"]), let w = number(row["width"]), let h = number(row["height"]),
                  w >= 4, h >= 4, frame.contains(CGRect(x: x, y: y, width: w, height: h)) else {
                throw DesktopError.invalidAction("Use visible image rectangles in full screenshot pixels.")
            }
            return CGRect(x: x, y: y, width: w, height: h).integral.intersection(frame)
        }
        stops = try Self.leaves(action).map { row in
            guard let x = number(row["x"]), let y = number(row["y"]) else { throw DesktopError.invalidCoordinates }
            let point = try snapshot.annotationPoint(x: x, y: y)
            let phrase = SpokenReplyPolicy.pointCue(row["say"] as? String ?? "")
            guard !phrase.isEmpty else { throw DesktopError.invalidAction("Each point needs a readable explanation.") }
            let card = row["card"] as? [String: Any] ?? [:]
            let regions = card["images"] as? [[String: Any]] ?? []
            guard regions.count <= 4 else { throw DesktopError.invalidAction("Use at most four crops for one subject.") }
            var rects = try regions.map(crop)
            let pixel = CGPoint(x: x, y: y)
            if let first = rects.first, !first.contains(pixel) {
                throw DesktopError.invalidAction("The first image must contain the point identifying the subject.")
            }
            if rects.isEmpty {
                let selected = snapshot.gestureRegions.map(\.bounds).first { $0.contains(pixel) }
                rects = [(selected ?? CGRect(x: x - 105, y: y - 76, width: 210, height: 152)).integral.intersection(frame)]
            }
            let subject = rects[0]
            if rects.count == 1 {
                let context = subject.insetBy(dx: -max(40, subject.width * 0.48), dy: -max(32, subject.height * 0.48)).integral.intersection(frame)
                if context != subject { rects.append(context) }
            }
            let title = AICursorCaptionPolicy.text(row["text"] as? String ?? "")
            let detail = String(SpokenReplyPolicy.cleanedText(card["detail"] as? String ?? "").prefix(360))
            return GuideStop(point: point, subject: snapshot.quartzRect(for: subject), imageRects: rects,
                             title: title, detail: detail.isEmpty ? phrase : detail, say: phrase,
                             publicArticle: allowPublicPhotos ? GuidePhotoLibrary.title(card["public_article"]) : nil)
        }
    }
}

extension DesktopSnapshot {
    func quartzRect(for pixels: CGRect) -> CGRect {
        CGRect(x: displayBounds.minX + pixels.minX * displayBounds.width / CGFloat(width),
               y: displayBounds.minY + pixels.minY * displayBounds.height / CGFloat(height),
               width: pixels.width * displayBounds.width / CGFloat(width),
               height: pixels.height * displayBounds.height / CGFloat(height))
    }
}

/// One hardware timeline for all the stops. Network latency and cursor motion cannot insert
/// silence between its samples. Only trim the outer quiet margin; pauses inside words stay intact.
struct GuideNarration {
    static let rate = 24_000
    let pcm: Data
    let startFrames: [Int]
    var duration: Double { Double(pcm.count / 2) / Double(Self.rate) }

    init(waves: [Data]) throws {
        guard (1...8).contains(waves.count) else { throw OpenAIError.voiceUnavailable }
        var audio = Data(), starts: [Int] = []
        for wave in waves {
            // Both OpenAI speech transports return our own canonical PCM WAV envelope.
            guard wave.count > 44, wave.count.isMultiple(of: 2),
                  wave.count <= SpeechAudioStreamAccumulator.maximumPCMBytes + 44,
                  wave.prefix(4) == Data("RIFF".utf8), wave[36..<40] == Data("data".utf8),
                  Array(wave[20..<28]) == [1, 0, 1, 0, 192, 93, 0, 0], wave[34] == 16 else {
                throw OpenAIError.voiceUnavailable
            }
            let frames = (wave.count - 44) / 2
            let range: Range<Int>? = wave.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                func voiced(_ frame: Int) -> Bool {
                    let i = 44 + 2 * frame
                    let bits = UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8
                    return abs(Int(Int16(bitPattern: bits))) > 90
                }
                guard let first = (0..<frames).first(where: voiced),
                      let last = (0..<frames).last(where: voiced) else { return nil }
                // Retain 25 ms ahead of the onset and 35 ms after the release for soft consonants.
                return max(0, first - 600)..<min(frames, last + 841)
            }
            guard let range else { throw OpenAIError.voiceUnavailable }
            starts.append(audio.count / 2)
            audio.append(wave[(44 + range.lowerBound * 2)..<(44 + range.upperBound * 2)])
        }
        pcm = audio
        startFrames = starts
    }

    /// Two simultaneous renders bound API spend in flight. Duplicate cues reuse the same result
    /// within a plan even when they would otherwise have missed the client's in-memory cache.
    @MainActor
    static func prepare(_ phrases: [String], render: @escaping @MainActor (String) async throws -> Data) async throws -> Self {
        guard (1...8).contains(phrases.count) else { throw OpenAIError.voiceUnavailable }
        var seen = Set<String>()
        let distinct = phrases.filter { seen.insert($0).inserted }
        var renders: [String: Data] = [:]
        try await withThrowingTaskGroup(of: (String, Data).self) { group in
            var pending = distinct.makeIterator()
            func submit(_ phrase: String) {
                group.addTask {
                    try Task.checkCancellation()
                    return (phrase, try await render(phrase))
                }
            }
            for _ in 0..<2 { if let phrase = pending.next() { submit(phrase) } }
            while let (phrase, wave) = try await group.next() {
                try Task.checkCancellation()
                renders[phrase] = wave
                if let next = pending.next() { submit(next) }
            }
        }
        try Task.checkCancellation()
        return try Self(waves: phrases.compactMap { renders[$0] })
    }
}

/// AVAudioPlayer.currentTime is the transport clock. Pausing for a covered object resumes
/// the same buffer at its original sample. The silent presentation uses a pausable local clock.
@MainActor
final class GuidePlayback: NSObject, AVAudioPlayerDelegate {
    let starts: [TimeInterval]
    let duration: TimeInterval
    private let player: AVAudioPlayer?
    private var resumedAt: TimeInterval?
    private var accumulated: TimeInterval = 0
    private(set) var finished = false
    private(set) var failed = false
    private var running = false
    private var lastPosition: TimeInterval = 0
    private var lastAdvance: TimeInterval = 0

    init(narration: GuideNarration?, stops: [GuideStop]) throws {
        if let narration {
            starts = narration.startFrames.map { Double($0) / Double(GuideNarration.rate) }
            duration = narration.duration
            let output = try AVAudioPlayer(data: OpenAIClient.wav(narration.pcm))
            guard output.prepareToPlay() else { throw StreamedSpeechError.outputStopped }
            player = output
        } else {
            var total: Double = 0
            starts = stops.map { stop in
                defer { total += min(9, max(3, Double(stop.detail.count) / 14)) }
                return total
            }
            duration = total
            player = nil
        }
        super.init()
        player?.delegate = self
    }
    var position: TimeInterval {
        if finished { return duration }
        if let player { return player.currentTime }
        return accumulated + (resumedAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0)
    }
    func resume() throws {
        guard !finished, !running else { return }
        if let player, !player.play() { throw StreamedSpeechError.outputStopped }
        resumedAt = ProcessInfo.processInfo.systemUptime
        lastAdvance = resumedAt ?? 0
        lastPosition = position
        running = true
    }
    func mute() { player?.volume = 0 }
    func pause() {
        guard running else { return }
        accumulated = position
        player?.pause()
        resumedAt = nil
        running = false
    }
    func stop() { running = false; player?.delegate = nil; player?.stop(); resumedAt = nil }
    func checkProgress() throws {
        if failed { throw StreamedSpeechError.outputStopped }
        guard running, !finished else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if position > lastPosition {
            lastPosition = position
            lastAdvance = now
        } else if player != nil, now - lastAdvance > 2.5 { throw StreamedSpeechError.outputStopped }
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in self?.finished = flag; self?.failed = !flag }
    }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in self?.failed = true }
    }
}
