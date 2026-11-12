import CoreGraphics
import XCTest
@testable import Doppiko

final class TranscriptScrollPolicyTests: XCTestCase {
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
