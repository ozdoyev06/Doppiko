import XCTest
@testable import Doppiko

final class AnswerLatencyMetricsTests: XCTestCase {
    func testLongAgentTaskIsNotReportedAsSlowSpeechOrPlayback() {
        var metrics = AnswerLatencyMetrics()
        metrics.beginOperation(at: 100)
        metrics.acceptFinalAnswer(at: 184)
        metrics.beginSynthesis(at: 184.1)
        metrics.receiveFirstPCM(at: 184.4)
        metrics.beginPlayback(at: 184.48)

        XCTAssertEqual(metrics.finalAnswerSeconds, 84, accuracy: 0.000_001)
        XCTAssertEqual(metrics.synthesisFirstPCMSeconds, 0.3, accuracy: 0.000_001)
        XCTAssertEqual(metrics.firstPCMToPlaybackSeconds, 0.08, accuracy: 0.000_001)
    }

    func testNewOperationDoesNotLeakPreviousAudioMeasurements() {
        var metrics = AnswerLatencyMetrics()
        metrics.beginOperation(at: 10)
        metrics.acceptFinalAnswer(at: 11)
        metrics.beginSynthesis(at: 11)
        metrics.receiveFirstPCM(at: 12)
        metrics.beginPlayback(at: 13)
        metrics.beginOperation(at: 20)

        XCTAssertEqual(metrics.diagnosticValues, ["finalAnswerSeconds": 0,
            "synthesisFirstPCMSeconds": 0, "firstPCMToPlaybackSeconds": 0])
        metrics.acceptFinalAnswer(at: 22)
        XCTAssertEqual(metrics.finalAnswerSeconds, 2)
        XCTAssertEqual(metrics.synthesisFirstPCMSeconds, 0, "A text-only answer has no measured synthesis")
    }

    func testRouteRecoveryAndAdditionalChunksKeepTheFirstTimings() {
        var metrics = AnswerLatencyMetrics()
        metrics.beginOperation(at: 100)
        metrics.acceptFinalAnswer(at: 105)
        metrics.beginSynthesis(at: 106)
        metrics.receiveFirstPCM(at: 107)
        metrics.beginPlayback(at: 107.08)
        metrics.acceptFinalAnswer(at: 108)
        metrics.beginSynthesis(at: 108)
        metrics.receiveFirstPCM(at: 109)
        metrics.beginPlayback(at: 110)

        XCTAssertEqual(metrics.finalAnswerSeconds, 5)
        XCTAssertEqual(metrics.synthesisFirstPCMSeconds, 1)
        XCTAssertEqual(metrics.firstPCMToPlaybackSeconds, 0.08, accuracy: 0.000_001)
    }

    func testInvalidOrOutOfOrderEventsDoNotFabricateCompletedStages() {
        var metrics = AnswerLatencyMetrics()
        metrics.acceptFinalAnswer(at: 1)
        metrics.beginSynthesis(at: 1)
        metrics.receiveFirstPCM(at: 1)
        metrics.beginPlayback(at: 1)
        metrics.beginOperation(at: 100)
        metrics.acceptFinalAnswer(at: .infinity)
        metrics.beginSynthesis(at: 99)
        metrics.receiveFirstPCM(at: 102)
        metrics.beginPlayback(at: 103)
        XCTAssertTrue(metrics.diagnosticValues.values.allSatisfy { $0 == 0 })

        metrics.beginSynthesis(at: 104)
        metrics.receiveFirstPCM(at: .nan)
        metrics.receiveFirstPCM(at: 103)
        metrics.beginPlayback(at: 106)
        XCTAssertEqual(metrics.synthesisFirstPCMSeconds, 0)
        XCTAssertEqual(metrics.firstPCMToPlaybackSeconds, 0)
        metrics.receiveFirstPCM(at: 107)
        metrics.beginPlayback(at: 106)
        XCTAssertEqual(metrics.synthesisFirstPCMSeconds, 3)
        XCTAssertEqual(metrics.firstPCMToPlaybackSeconds, 0)
    }

    func testCachedSpeechCanArriveAndScheduleImmediately() {
        var metrics = AnswerLatencyMetrics()
        metrics.beginOperation(at: 100)
        metrics.acceptFinalAnswer(at: 101)
        metrics.beginSynthesis(at: 101)
        metrics.receiveFirstPCM(at: 101)
        metrics.beginPlayback(at: 101)
        // Duplicate callbacks must not turn a cache hit into a long latency.
        metrics.receiveFirstPCM(at: 103)
        metrics.beginPlayback(at: 104)

        XCTAssertEqual(metrics.finalAnswerSeconds, 1)
        XCTAssertEqual(metrics.synthesisFirstPCMSeconds, 0)
        XCTAssertEqual(metrics.firstPCMToPlaybackSeconds, 0)
    }
}
