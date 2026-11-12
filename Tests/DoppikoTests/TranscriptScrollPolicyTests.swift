import CoreGraphics
import Foundation
import XCTest
@testable import Doppiko

final class TranscriptScrollPolicyTests: XCTestCase {
    @MainActor func testDelayedContentEventsCannotOverrideNewerHistoryReadingIntent() {
        let state = TranscriptScrollState()
        state.resumeFollowing(source: "companion_reveal")
        state.userScrolled(remainingDistance: 1_300)
        let revision = state.intentRevision
        for source in ["message", "streaming", "task_status", "transcript", "consent"] {
            state.contentChanged(source: source)
        }
        XCTAssertFalse(state.followsLatest)
        XCTAssertEqual(state.intentRevision, revision)
        XCTAssertEqual(state.lastRequestSource, "companion_reveal")
    }

    @MainActor func testManualHistoryReadingInvalidatesPendingRevealUntilExplicitResume() {
        let state = TranscriptScrollState()
        state.resumeFollowing()
        let revealRevision = state.intentRevision
        state.userScrolled(remainingDistance: 1_300)
        XCTAssertFalse(state.followsLatest)
        XCTAssertNotEqual(state.intentRevision, revealRevision, "An earlier delayed reveal must no longer reposition this reader")
        let readingRevision = state.intentRevision
        state.resumeFollowing()
        XCTAssertTrue(state.followsLatest)
        XCTAssertNotEqual(state.intentRevision, readingRevision)
    }

    @MainActor func testManualReturnToLatestResumesFollowingAndInvalidatesOlderPositioning() {
        let state = TranscriptScrollState()
        state.userScrolled(remainingDistance: 1_300)
        let readingRevision = state.intentRevision
        state.userScrolled(remainingDistance: 12)
        XCTAssertTrue(state.followsLatest)
        XCTAssertNotEqual(state.intentRevision, readingRevision)
    }

    func testFlippedNativeTranscriptFollowsOnlyNearItsLatestMessages() {
        let document = CGRect(x: 0, y: 0, width: 440, height: 2_000)
        let latest = CGRect(x: 0, y: 1_700, width: 440, height: 300)
        let readingHistory = CGRect(x: 0, y: 400, width: 440, height: 300)
        XCTAssertEqual(TranscriptScrollPolicy.remainingDistance(documentBounds: document, visibleRect: latest, isFlipped: true), 0)
        XCTAssertTrue(TranscriptScrollPolicy.followsLatest(remainingDistance: 0))
        let distance = TranscriptScrollPolicy.remainingDistance(documentBounds: document, visibleRect: readingHistory, isFlipped: true)
        XCTAssertEqual(distance, 1_300)
        XCTAssertFalse(TranscriptScrollPolicy.followsLatest(remainingDistance: distance!))
    }

    func testNonFlippedDocumentAndNonzeroOriginMeasureTheBottomCorrectly() {
        let document = CGRect(x: 0, y: -20, width: 440, height: 2_000)
        XCTAssertEqual(TranscriptScrollPolicy.remainingDistance(documentBounds: document,
            visibleRect: CGRect(x: 0, y: -20, width: 440, height: 300), isFlipped: false), 0)
        XCTAssertEqual(TranscriptScrollPolicy.remainingDistance(documentBounds: document,
            visibleRect: CGRect(x: 0, y: 400, width: 440, height: 300), isFlipped: false), 420)
    }

    func testSmallBottomMarginAndOverscrollKeepFollowingWithoutTreatingHistoryAsLatest() {
        XCTAssertTrue(TranscriptScrollPolicy.followsLatest(remainingDistance: 44))
        XCTAssertFalse(TranscriptScrollPolicy.followsLatest(remainingDistance: 45))
        XCTAssertFalse(TranscriptScrollPolicy.followsLatest(remainingDistance: .infinity))
        let distance = TranscriptScrollPolicy.remainingDistance(documentBounds: CGRect(x: 0, y: 0, width: 440, height: 200),
            visibleRect: CGRect(x: 0, y: 0, width: 440, height: 300), isFlipped: true)
        XCTAssertEqual(distance, 0)
    }

    func testInvalidViewportCannotSilentlyResumeFollowing() {
        XCTAssertNil(TranscriptScrollPolicy.remainingDistance(documentBounds: CGRect(x: 0, y: 0, width: 440, height: 2_000),
            visibleRect: CGRect(x: 0, y: 0, width: 440, height: 0), isFlipped: true))
        XCTAssertFalse(TranscriptScrollPolicy.followsLatest(remainingDistance: .nan))
    }
}
