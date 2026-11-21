import AppKit
import AVFoundation
import XCTest
@testable import Doppiko

final class GuidePresentationTests: XCTestCase {
    private func wave(level: Int16 = 800, silence: Int = 6000) -> Data {
        // A long network/provider margin on both sides and a deliberate 100 ms in-sentence pause.
        let body = Array(repeating: level, count: 4200) + Array(repeating: 0, count: 2400) + Array(repeating: level, count: 4200)
        let samples = Array(repeating: Int16(0), count: silence) + body + Array(repeating: 0, count: silence)
        return OpenAIClient.wav(samples.withUnsafeBytes { Data($0) })
    }

    private func screenshot() throws -> DesktopSnapshot {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 240,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 1600, bitsPerPixel: 32))
        let raw = try XCTUnwrap(bitmap.bitmapData)
        for y in 0..<240 {
            for x in 0..<400 {
                let i = y * 1600 + x * 4
                raw[i] = x < 200 ? 48 : 170; raw[i + 1] = y < 100 ? 190 : 51; raw[i + 2] = 80; raw[i + 3] = 255
            }
        }
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        return DesktopSnapshot(jpegData: data, width: 400, height: 240,
            displayBounds: CGRect(x: -800, y: 40, width: 800, height: 480), displayID: 2, cursor: .zero, trail: [], capturedAt: Date(),
            guideWindows: [])
    }

    private let first: [String: Any] = ["action": "point", "x": 82, "y": 72, "say": "Здесь башня.", "text": "Башня",
        "card": ["detail": "Башня в левой части снимка.", "images": [["x": 45, "y": 30, "width": 75, "height": 110]]]]
    private let second: [String: Any] = ["action": "point", "x": 290, "y": 170, "say": "こちらが橋です。", "text": "橋"]

    @MainActor
    func testPlaybackTrackHasNoSchedulingGapDespiteOutOfOrderSlowRenders() async throws {
        let a = wave(), b = wave(level: 1200), c = wave(level: 1500)
        var started: [String] = [], finished: [String] = [], active = 0, peak = 0
        let track = try await GuideNarration.prepare(["one", "two", "three", "one"]) { phrase in
            started.append(phrase); active += 1; peak = max(peak, active)
            defer { active -= 1 }
            try await Task.sleep(for: .milliseconds(phrase == "one" ? 150 : 8))
            finished.append(phrase)
            return phrase == "one" ? a : (phrase == "two" ? b : c)
        }
        XCTAssertEqual(Set(started), ["one", "two", "three"])
        XCTAssertEqual(started.count, 3)
        XCTAssertEqual(peak, 2)
        XCTAssertEqual(finished.first, "two")
        let stride = 600 + 10800 + 840
        XCTAssertEqual(track.startFrames, [0, stride, stride * 2, stride * 3])
        let samples = track.pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        XCTAssertEqual(samples.count, stride * 4)
        XCTAssertEqual(samples[600], 800)
        XCTAssertEqual(samples[stride + 600], 1200)
        XCTAssertTrue(samples[4800..<7200].allSatisfy { $0 == 0 }, "Preserve a pause inside the utterance")
        for boundary in track.startFrames.dropFirst() {
            let left = try XCTUnwrap(samples[..<boundary].lastIndex(where: { $0 != 0 }))
            let right = try XCTUnwrap(samples[boundary...].firstIndex(where: { $0 != 0 }))
            XCTAssertEqual(Double(right - left - 1) / 24_000, 0.060, accuracy: 0.0001)
        }
    }

    func testSiblingPointCallsShareATrackAndMixedCallsStaySeparate() {
        let a = AIToolCall(name: "desktop_action", arguments: first, callID: "one")
        var row = second
        row["concludes_explanation"] = true
        let b = AIToolCall(name: "desktop_action", arguments: row, callID: "two")
        let combined = GuidePlan.combinedCall([a, b])
        XCTAssertEqual(combined?.arguments["concludes_explanation"] as? Bool, true)
        XCTAssertEqual((combined?.arguments["actions"] as? [[String: Any]])?.compactMap { $0["say"] as? String },
                       ["Здесь башня.", "こちらが橋です。"])
        let click = AIToolCall(name: "desktop_action", arguments: ["action": "click"], callID: "click")
        XCTAssertNil(GuidePlan.combinedCall([a, click, b]))
    }

    func testInvalidAudioNeverBecomesSuccessfulEmptySpeech() {
        XCTAssertThrowsError(try GuideNarration(waves: [Data()]))
        XCTAssertThrowsError(try GuideNarration(waves: [OpenAIClient.wav(Data(count: 1200))]))
    }

    @MainActor
    func testPauseResumesSamePreparedAudioAtPlaybackClock() async throws {
        let track = try GuideNarration(waves: [wave(), wave()])
        let clock = try GuidePlayback(narration: track, stops: [])
        defer { clock.stop() }
        clock.mute()
        try clock.resume()
        try await Task.sleep(for: .milliseconds(160))
        clock.pause()
        let position = clock.position
        XCTAssertGreaterThan(position, 0.015)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(position, clock.position, accuracy: 0.015)
        try clock.resume()
        let deadline = Date().addingTimeInterval(3)
        while !clock.finished && Date() < deadline {
            try clock.checkProgress()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(clock.finished)
        XCTAssertEqual(clock.position, track.duration, accuracy: 0.001)
    }

    @MainActor
    func testCardGalleryUsesSubjectPixelsAndStaysInsideSecondaryScreen() throws {
        let snapshot = try screenshot()
        let plan = try GuidePlan(action: ["action": "batch", "actions": [first, second], "concludes_explanation": true], snapshot: snapshot)
        XCTAssertEqual(plan.stops.map(\.say), ["Здесь башня.", "こちらが橋です。"])
        XCTAssertTrue(plan.concludes)
        let subject = plan.stops[0]
        XCTAssertEqual(subject.point, CGPoint(x: -636, y: 184))
        XCTAssertEqual(subject.imageRects.count, 2)
        XCTAssertTrue(subject.subject.contains(subject.point))
        XCTAssertTrue(subject.imageRects[1].contains(subject.imageRects[0]))
        let bounds = CGRect(x: -800, y: 40, width: 800, height: 480)
        let frame = GuideCardLayout.frame(at: subject.point, avoiding: subject.subject, size: CGSize(width: 276, height: 258), visible: bounds)
        XCTAssertTrue(bounds.contains(frame))
        XCTAssertFalse(frame.intersects(subject.subject))
        let images = subject.imageRects.compactMap { plan.image.cropping(to: $0) }.map { NSImage(cgImage: $0, size: .zero) }
        let pager = GuideCardPager(images: images)
        pager.move(1); XCTAssertEqual(pager.index, 1)
        pager.move(1); XCTAssertEqual(pager.index, 1)
        pager.move(-1); XCTAssertEqual(pager.index, 0)
        var bad = first
        bad["card"] = ["images": [["x": 290, "y": 30, "width": 30, "height": 40]]]
        XCTAssertThrowsError(try GuidePlan(action: bad, snapshot: snapshot))
        XCTAssertFalse(GuidePlan.isNarratedPointSequence(["action": "batch", "actions": [first, ["action": "click"]]]))
    }

    @MainActor
    func testWikipediaPhotosLeadTheGalleryAndNewDownloadsKeepTheReadersChosenImage() throws {
        let screenshot = try screenshot()
        let local = try XCTUnwrap(NSImage(data: screenshot.jpegData))
        let pager = GuideCardPager(images: [local, local])
        let article = GuideArticle(title: "Башня", extract: "Проверенный текст статьи.", source: URL(string: "https://ru.wikipedia.org/wiki/Test")!, files: [])
        pager.showArticle(article)
        func photo(_ id: Int) -> GuideReferencePhoto {
            .init(data: screenshot.jpegData, artist: "Author", license: "CC BY-SA", source: URL(string: "https://commons.wikimedia.org/wiki/File:Test" + String(id))!, licenseURL: nil)
        }
        let a = photo(1), b = photo(2)
        pager.append(a)
        XCTAssertEqual(pager.currentPhoto?.source, a.source)
        XCTAssertEqual(pager.article?.extract, article.extract)
        pager.move(1)
        XCTAssertNil(pager.currentPhoto)
        pager.append(b)
        pager.append(b)
        XCTAssertEqual(pager.index, 2)
        XCTAssertEqual(pager.images.count, 4)
        XCTAssertNil(pager.currentPhoto)
        pager.move(-1)
        XCTAssertEqual(pager.currentPhoto?.source, b.source)
    }

    func testPhotoEnrichmentIsOptionalAndNeverTreatsPathsOrURLsAsArticles() throws {
        var action = first
        action["card"] = ["detail": "Описание.", "public_article": "Burj Khalifa"]
        let frame = try screenshot()
        XCTAssertNil(try GuidePlan(action: action, snapshot: frame).stops[0].publicArticle)
        XCTAssertEqual(try GuidePlan(action: action, snapshot: frame, allowPublicPhotos: true).stops[0].publicArticle, "Burj Khalifa")
        XCTAssertNil(GuidePhotoLibrary.title("/Users/person/private"))
        XCTAssertNil(GuidePhotoLibrary.title("https://example.org"))
        XCTAssertNil(GuidePhotoLibrary.title("person@example.org"))
    }

    @MainActor
    func testChangedSubjectStopsAtUnfinishedPointAndRemovesCard() async throws {
        let app = NSApplication.shared
        var frame = try screenshot()
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a WindowServer session") }
        frame = DesktopSnapshot(jpegData: frame.jpegData, width: frame.width, height: frame.height,
            displayBounds: CGDisplayBounds(CGMainDisplayID()), displayID: CGMainDisplayID(), cursor: .zero,
            trail: [], capturedAt: Date(), guideWindows: [])
        XCTAssertGreaterThan(screen.frame.width, 0)
        let plan = try GuidePlan(action: ["action": "batch", "actions": [first, second]], snapshot: frame)
        let session = GuideSession()
        var visited: [CGPoint] = []
        do {
            try await session.run(plan: plan, language: .english, reducedMotion: true, render: nil,
                inspect: { _ in visited.isEmpty ? .visible : .changed }, validate: {},
                waitForPreviousSpeech: {}, approach: { _ in }, drive: { _ in }, land: { visited.append($0) },
                speaking: { _ in }, audioFailure: { XCTFail(String(describing: $0)) }, mayUncover: { _ in false })
            XCTFail("A changed subject must invalidate this plan")
        } catch let change as GuideSceneChanged {
            XCTAssertTrue(change.completed.isEmpty)
            XCTAssertEqual(change.pending, plan.stops.map(\.title))
        }
        XCTAssertEqual(visited, [plan.stops[0].point])
        XCTAssertFalse(app.windows.contains { $0.identifier?.rawValue == "DoppikoGuideCard" && $0.isVisible })
    }

    func testLiveOptionalLandmarkPhotoContainsImageAndAttribution() async throws {
        guard ProcessInfo.processInfo.environment["DOPPIKO_TEST_PUBLIC_PHOTO"] == "1" else {
            throw XCTSkip("Opt-in Wikimedia network test")
        }
        let loadedArticle = await GuidePhotoLibrary.shared.article(for: "Бурдж-Халифа", language: "ru")
        let article = try XCTUnwrap(loadedArticle)
        XCTAssertEqual(article.source.host, "ru.wikipedia.org")
        XCTAssertGreaterThan(article.extract.count, 30)
        XCTAssertFalse(article.files.isEmpty)
        let loaded = await GuidePhotoLibrary.shared.photo(for: "Burj Khalifa")
        let photo = try XCTUnwrap(loaded)
        XCTAssertNotNil(NSImage(data: photo.data))
        XCTAssertFalse(photo.artist.isEmpty)
        XCTAssertFalse(photo.license.isEmpty)
        XCTAssertEqual(photo.source.host, "commons.wikimedia.org")
    }

    func testObstructingWindowMovesTheShortestDistanceClearOfAllPendingSubjects() throws {
        let screen = CGRect(x: -900, y: 30, width: 900, height: 620)
        let cover = CGRect(x: -700, y: 170, width: 225, height: 220)
        let first = CGRect(x: -670, y: 220, width: 80, height: 90)
        let next = CGRect(x: -490, y: 250, width: 75, height: 65)
        let placed = try XCTUnwrap(GuideWindowPlacement.frame(for: cover, avoiding: [first, next], within: screen))
        XCTAssertTrue(screen.contains(placed))
        XCTAssertEqual(placed.size, cover.size)
        for subject in [first, next] { XCTAssertTrue(placed.intersection(subject.insetBy(dx: -12, dy: -12)).isEmpty) }
        XCTAssertLessThan(hypot(placed.minX - cover.minX, placed.minY - cover.minY), 175)
        XCTAssertNil(GuideWindowPlacement.frame(for: screen, avoiding: [first], within: screen))
    }

    func testCoveringWindowIsIdentifiedOnlyWhenTheSubjectChanges() throws {
        var snapshot = try screenshot()
        let original = GuideWindow(id: 1, pid: 20, bounds: snapshot.displayBounds, layer: 0)
        snapshot.guideWindows = [original]
        let plan = try GuidePlan(action: first, snapshot: snapshot)
        let scene = try GuideScene(stop: plan.stops[0], image: plan.image, snapshot: snapshot)
        let popup = GuideWindow(id: 2, pid: 40, bounds: scene.sampleArea, layer: 0)
        let changed = try GuidePatch(XCTUnwrap(plan.image.cropping(to: CGRect(x: 225, y: 160, width: 60, height: 60))))
        XCTAssertEqual(scene.classify(windows: [popup, original], patch: scene.reference), .visible)
        XCTAssertEqual(scene.classify(windows: [popup, original], patch: changed), .covered(popup, at: plan.stops[0].point))
        XCTAssertEqual(scene.classify(windows: [original], patch: changed), .changed)
        XCTAssertEqual(scene.classify(windows: [popup], patch: changed), .changed)
    }
}
