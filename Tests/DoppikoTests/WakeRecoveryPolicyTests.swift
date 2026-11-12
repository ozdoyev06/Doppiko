import XCTest
@testable import Doppiko

final class WakeRecoveryPolicyTests: XCTestCase {
    func testTransientFailureBurstIsBoundedAndBacksOff() {
        var policy = WakeRecoveryPolicy()
        XCTAssertEqual(policy.nextDelay(retryable: true, now: 10), 0.6)
        XCTAssertEqual(policy.nextDelay(retryable: true, now: 11), 1.5)
        XCTAssertEqual(policy.nextDelay(retryable: true, now: 13), 4)
        XCTAssertNil(policy.nextDelay(retryable: true, now: 18))
        XCTAssertEqual(policy.nextDelay(retryable: true, now: 80), 0.6)
    }
    func testPermissionFailuresNeverScheduleAndManualRetryResetsBurst() {
        var policy = WakeRecoveryPolicy()
        XCTAssertNil(policy.nextDelay(retryable: false, now: 1))
        XCTAssertEqual(policy.attempts, 0)
        _ = policy.nextDelay(retryable: true, now: 2)
        policy.reset()
        XCTAssertEqual(policy.nextDelay(retryable: true, now: 3), 0.6)
    }
}
