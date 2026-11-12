import XCTest
@testable import Doppiko

final class HotkeyLaunchPolicyTests: XCTestCase {
    func testFreshHeldChordLaunchesOnceUntilReleaseAndNewPress() {
        var policy = HotkeyLaunchPolicy()
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 0))
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 1))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 20))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 21))
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 22))
    }

    func testMainAlreadyRunningConsumesChordSoItsExitCannotDoubleTrigger() {
        var policy = HotkeyLaunchPolicy()
        XCTAssertFalse(policy.shouldLaunch(chordHeld: true, mainRunning: true, sessionLocked: false, now: 1))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 2))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 3))
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 4))
    }

    func testLockedPressIsNotReplayedWhenSessionUnlocks() {
        var policy = HotkeyLaunchPolicy()
        XCTAssertFalse(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: true, now: 1))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 2))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 3))
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 4))
    }

    func testFailedLaunchCooldownStillRequiresFreshPressAfterExpiry() {
        var policy = HotkeyLaunchPolicy(failureCooldown: 3)
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 1))
        let attempt = policy.activeAttemptID
        policy.recordLaunchResult(succeeded: false, now: 1.1, attemptID: attempt)
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 2))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 3))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 10))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 11))
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 12))
    }

    func testRapidSecondPressCannotDuplicatePendingColdLaunch() {
        var policy = HotkeyLaunchPolicy(startupGrace: 5)
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 1))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 1.1))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 1.2))
    }

    func testReleaseBeforeMainBecomesReadyCannotCreateAnotherLaunchOrReplay() {
        var policy = HotkeyLaunchPolicy()
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 1))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 1.1))
        policy.recordLaunchResult(succeeded: true, now: 2)
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: true, sessionLocked: false, now: 3))
        XCTAssertNil(policy.activeAttemptID)
        // The only output is an open-GUI decision. Voice observes current keys
        // in the main process; this reducer never emits a recording command.
    }

    func testLateFailureFromOldAttemptCannotBlockNewAttempt() {
        var policy = HotkeyLaunchPolicy(failureCooldown: 100, startupGrace: 1)
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 1))
        let first = policy.activeAttemptID
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 2))
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 3))
        let second = policy.activeAttemptID
        XCTAssertNotEqual(first, second)
        policy.recordLaunchResult(succeeded: false, now: 4, attemptID: first)
        XCTAssertEqual(policy.activeAttemptID, second)
        policy.recordLaunchResult(succeeded: true, now: 4, attemptID: second)
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 5))
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 6))
    }
}
