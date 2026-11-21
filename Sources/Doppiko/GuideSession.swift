import AppKit

/// A session exists only while Doppiko is giving a requested on-screen explanation.
/// Cursor motion samples the audio clock; presenting a card or moving to the next target never gates playback.
@MainActor
final class GuideSession {
    typealias Render = @MainActor (String) async throws -> Data
    typealias Inspect = @MainActor (Int) async throws -> GuideVisibility

    private let card = GuideCard()
    private let recovery = GuideWindowRecovery()
    private var audio: GuidePlayback?
    private var loading: Task<GuideNarration, Error>?
    private var observer: Task<Void, Never>?
    private var photographs: Task<Void, Never>?
    private var articles: [String: GuideArticle] = [:]
    private var references: [String: [GuideReferencePhoto]] = [:]
    private var cancelled = false
    private var muted = false
    private var stoppedForScene = false
    private var observationError: Error?
    private var index = 0
    private var completed = 0

    func cancel() {
        cancelled = true
        observer?.cancel()
        photographs?.cancel()
        loading?.cancel()
        audio?.stop()
        card.hide()
        recovery.restore()
    }
    func mute() { muted = true; loading?.cancel(); audio?.mute() }

    func run(plan: GuidePlan, language: AppLanguage, reducedMotion: Bool, render: Render?, speechHistory: SpokenHistory = .init(),
             didSpeak: @escaping @MainActor (String) -> Void = { _ in },
             inspect: @escaping Inspect, validate: @escaping @MainActor () throws -> Void,
             waitForPreviousSpeech: @MainActor () async throws -> Void,
             approach: @MainActor (CGPoint) async throws -> Void, drive: @MainActor (CGPoint) -> Void,
             land: @escaping @MainActor (CGPoint) throws -> Void, speaking: @escaping @MainActor (Bool) -> Void,
             audioFailure: @MainActor (Error) -> Void, mayUncover: @escaping @MainActor (GuideWindow) -> Bool) async throws {
        defer { cancel(); speaking(false) }
        let stops = plan.stops
        var planned = speechHistory
        let narration = stops.map { planned.takeNew($0.say) }
        func check() throws {
            try Task.checkCancellation()
            guard !cancelled else { throw CancellationError() }
            try validate()
        }
        func changed() -> GuideSceneChanged {
            GuideSceneChanged(completed: stops.prefix(completed).map(\.say), pending: stops.dropFirst(completed).map { $0.title.isEmpty ? $0.say : $0.title })
        }
        func checkVisibility(_ subject: Int) async throws -> Bool {
            try check()
            var state = try await inspect(subject)
            try check()
            guard subject >= index, state != .visible else { return false }
            audio?.pause()
            speaking(false)
            card.hide()
            stoppedForScene = true
            // Give a transient menu time to disappear, or wait for the minimize animation.
            // A confirmed content change must be replanned from a new image.
            var sawCover = false
            var consecutiveVisible = 0
            var resumeAfter: TimeInterval = 0
            for attempt in 0..<18 {
                if case let .covered(window, point) = state {
                    sawCover = true
                    if mayUncover(window), recovery.uncover(window, at: point, avoiding: stops.dropFirst(index).map(\.subject)) {
                        // Quartz can briefly expose the original, then sweep the animating window
                        // across it again. Keep the transport paused through that transition.
                        resumeAfter = ProcessInfo.processInfo.systemUptime + 0.85
                    }
                }
                // During the Dock/Stage Manager animation the covering window can be off the
                // target while its last composited pixels are still present.
                if state == .changed, !sawCover, attempt >= 2 { break }
                try await Task.sleep(for: .milliseconds(140))
                try check()
                state = try await inspect(subject)
                try check()
                if state == .visible {
                    consecutiveVisible += 1
                    if consecutiveVisible >= 2, ProcessInfo.processInfo.systemUptime >= resumeAfter {
                        stoppedForScene = false
                        return true
                    }
                } else { consecutiveVisible = 0 }
            }
            throw changed()
        }
        for i in stops.indices { _ = try await checkVisibility(i) }
        if stops.contains(where: { $0.publicArticle != nil }) {
            let edition = GuidePhotoLibrary.language(for: stops.map(\.say).joined(separator: " "), fallback: language)
            photographs = Task { @MainActor [weak self] in
                guard let self else { return }
                var seen = Set<String>()
                var pending = stops.compactMap(\.publicArticle).filter { seen.insert($0).inserted }.makeIterator()
                await withTaskGroup(of: Void.self) { group in
                    func submit(_ title: String) {
                        group.addTask { @MainActor in
                            guard !Task.isCancelled,
                                  let article = await GuidePhotoLibrary.shared.article(for: title, language: edition),
                                  !Task.isCancelled, !self.cancelled else { return }
                            self.articles[title] = article
                            if stops[self.index].publicArticle == title { self.card.pager?.showArticle(article) }
                            for file in article.files {
                                guard !Task.isCancelled, !self.cancelled else { return }
                                guard let photo = await GuidePhotoLibrary.shared.photo(file: file), !Task.isCancelled, !self.cancelled else { continue }
                                self.references[title, default: []].append(photo)
                                if stops[self.index].publicArticle == title { self.card.pager?.append(photo) }
                                if self.references[title, default: []].count >= 3 { break }
                            }
                        }
                    }
                    for _ in 0..<2 { if let title = pending.next() { submit(title) } }
                    while await group.next() != nil {
                        if Task.isCancelled { group.cancelAll(); return }
                        if let title = pending.next() { submit(title) }
                    }
                }
            }
        }
        if let render {
            loading = Task { try await GuideNarration.prepare(narration, render: render) }
        }
        try await approach(stops[0].point)
        var track: GuideNarration?
        if let loading {
            do { track = try await withTaskCancellationHandler(operation: { try await loading.value }, onCancel: { loading.cancel() }) }
            catch {
                try check()
                if !muted {
                    if error is CancellationError { throw error }
                    audioFailure(error)
                }
            }
        }
        loading = nil
        try await waitForPreviousSpeech()
        try check()
        // The source may have changed while speech was being rendered.
        for i in stops.indices { _ = try await checkVisibility(i) }
        let clock: GuidePlayback
        do { clock = try GuidePlayback(narration: track, stops: stops) }
        catch {
            audioFailure(error)
            track = nil
            clock = try GuidePlayback(narration: nil, stops: stops)
        }
        audio = clock
        if muted { clock.mute() }
        let hasVoice = track != nil
        func present(_ i: Int) throws {
            try land(stops[i].point)
            try card.show(stops[i], source: plan.image, language: language, reducedMotion: reducedMotion)
            if let title = stops[i].publicArticle {
                if let article = articles[title] { card.pager?.showArticle(article) }
                for photo in references[title] ?? [] { card.pager?.append(photo) }
            }
        }
        try present(0)
        try clock.resume()
        speaking(hasVoice && !muted)
        observer = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(240))
                    let current = self.index
                    let last = min(current + 1, stops.count - 1)
                    for subject in current...last {
                        // Ignore a stale result for a stop already left during the screen read.
                        let didRecover = try await checkVisibility(subject)
                        try check()
                        if didRecover {
                            try present(self.index)
                            try clock.resume()
                            speaking(hasVoice && !self.muted)
                        }
                    }
                }
            } catch is CancellationError { }
            catch {
                if !Task.isCancelled { clock.pause(); self.observationError = error }
            }
        }
        var leaving: Int?
        while true {
            var sleepMS = 40.0
            try check()
            if let observationError { throw observationError }
            try clock.checkProgress()
            let t = clock.position
            if !stoppedForScene {
                if clock.finished || t >= clock.duration {
                    // Only the final inspection owns the scene from here.
                    observer?.cancel()
                    await observer?.value
                    try check()
                    if let observationError { throw observationError }
                    guard index == stops.count - 1 else { throw changed() }
                    _ = try await checkVisibility(index)
                    if hasVoice && !muted { didSpeak(narration[index]) }
                    completed = stops.count
                    break
                }
                let next = index + 1
                if next < stops.count {
                    let boundary = clock.starts[next]
                    if t >= boundary {
                        if hasVoice && !muted { didSpeak(narration[index]) }
                        completed = next
                        index = next
                        leaving = nil
                        try present(next)
                    } else {
                        let a = stops[index].point, b = stops[next].point
                        let lead = min(DesktopMotion.duration(distance: hypot(b.x - a.x, b.y - a.y), reducedMotion: reducedMotion),
                                       (boundary - clock.starts[index]) * 0.35)
                        sleepMS = min(60, max(12, (boundary - lead - t) * 1000))
                        if lead > 0, t > boundary - lead {
                            if leaving != index { card.hide(animated: !reducedMotion); leaving = index }
                            let u = DesktopMotion.ease((t - boundary + lead) / lead)
                            drive(CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u))
                        }
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(sleepMS))
        }
    }
}
