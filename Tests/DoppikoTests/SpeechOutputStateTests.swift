import Foundation
import XCTest
@testable import Doppiko

final class SpeechOutputStateTests: XCTestCase {
    private let hardware = SpeechOutputFormat(sampleRate: 48_000, channels: 2)

    func testUnavailableHardwareCannotActivateOrAcceptPCM() {
        for format in [SpeechOutputFormat(sampleRate: 0, channels: 0),
                       .init(sampleRate: 48_000, channels: 0),
                       .init(sampleRate: .nan, channels: 2),
                       .init(sampleRate: .infinity, channels: 2)] {
            var state = SpeechOutputState()
            let token = state.beginAttempt()
            XCTAssertFalse(state.activate(token, format: format, engineRunning: true))
            XCTAssertFalse(state.acceptBuffer(for: token))
            XCTAssertFalse(state.isStarted)
            XCTAssertFalse(state.receivedAudio)
        }
        var state = SpeechOutputState()
        let token = state.beginAttempt()
        XCTAssertFalse(state.activate(token, format: hardware, engineRunning: false))
        XCTAssertFalse(state.acceptBuffer(for: token))
    }

    func testRouteInterruptionStopsDeliveryButPreservesAlreadyStreamedAudio() {
        var state = SpeechOutputState()
        let token = state.beginAttempt()
        XCTAssertTrue(state.activate(token, format: hardware, engineRunning: true))
        XCTAssertTrue(state.acceptBuffer(for: token))
        XCTAssertTrue(state.invalidate(for: token))
        XCTAssertFalse(state.isStarted)
        XCTAssertTrue(state.wasInterrupted)
        XCTAssertTrue(state.receivedAudio, "A fallback must not replay audio from the same paid response")
        XCTAssertFalse(state.acceptBuffer(for: token))
        XCTAssertFalse(state.acceptsCallback(for: token))
        XCTAssertFalse(state.invalidate(for: token))
    }

    func testNewBeginRejectsOldDeviceNotificationsAndCompletions() {
        var state = SpeechOutputState()
        let old = state.beginAttempt()
        XCTAssertTrue(state.activate(old, format: hardware, engineRunning: true))
        XCTAssertTrue(state.acceptBuffer(for: old))
        state.stop()
        let current = state.beginAttempt()
        XCTAssertTrue(state.activate(current, format: .init(sampleRate: 44_100, channels: 2), engineRunning: true))
        XCTAssertFalse(state.invalidate(for: old))
        XCTAssertFalse(state.acceptsCallback(for: old))
        XCTAssertFalse(state.acceptBuffer(for: old))
        XCTAssertTrue(state.isStarted)
        XCTAssertFalse(state.receivedAudio)
        XCTAssertTrue(state.acceptBuffer(for: current))
    }

    func testSilentWarmupCancellationDoesNotInventAudioOrRestart() {
        var state = SpeechOutputState()
        let token = state.beginAttempt()
        XCTAssertTrue(state.activate(token, format: hardware, engineRunning: true))
        state.stop()
        XCTAssertFalse(state.isStarted)
        XCTAssertFalse(state.receivedAudio)
        XCTAssertFalse(state.acceptBuffer(for: token))
        XCTAssertFalse(state.activate(token, format: hardware, engineRunning: true))
    }

    func testExplicitStopKeepsReceivedMarkerUntilTheNextStream() {
        var state = SpeechOutputState()
        let first = state.beginAttempt()
        XCTAssertTrue(state.activate(first, format: hardware, engineRunning: true))
        XCTAssertTrue(state.acceptBuffer(for: first))
        state.stop()
        XCTAssertTrue(state.receivedAudio)
        XCTAssertFalse(state.isStarted)
        XCTAssertFalse(state.acceptsCallback(for: first))
        let next = state.beginAttempt()
        XCTAssertNotEqual(first, next)
        XCTAssertFalse(state.receivedAudio)
        XCTAssertFalse(state.wasInterrupted)
    }
}
