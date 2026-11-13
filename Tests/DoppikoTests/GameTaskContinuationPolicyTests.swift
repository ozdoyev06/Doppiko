import Foundation
import XCTest
@testable import Doppiko

final class GameTaskContinuationPolicyTests: XCTestCase {
    func testOneShortLeaseDoesNotFinishThirtySecondsOfDriving() {
        var policy = GameTaskContinuationPolicy(userRequest: "Drive the car in Motor Coast for 30 seconds")
        XCTAssertEqual(policy.intent, .duration(30))
        XCTAssertTrue(policy.recordCompletedPlan(plan(), result: report(seconds: 3)))
        XCTAssertEqual(policy.terminalDecision(objectiveVerified: true), .needsObservation)
        policy.recordObservation()
        XCTAssertEqual(policy.terminalDecision(objectiveVerified: true), .continueTask)
        XCTAssertEqual(policy.remainingControlSeconds, 27)
        for _ in 0..<9 {
            XCTAssertTrue(policy.recordCompletedPlan(plan(), result: report(seconds: 3)))
            policy.recordObservation()
        }
        XCTAssertEqual(policy.completedPlanCount, 10)
        XCTAssertEqual(policy.terminalDecision(), .allowFinal)
    }

    func testOpenEndedPlayContinuesEvenAfterAnObjectiveCheckpoint() {
        var policy = GameTaskContinuationPolicy(userRequest: "Играй в Motor Coast пока я не скажу стоп")
        XCTAssertEqual(policy.intent, .untilStopped)
        for request in ["Можешь поиграть в Motor Coast", "Давай играть в эту игру", "Играйте в Motor Coast"] {
            XCTAssertTrue(GameTaskContinuationPolicy(userRequest: request).requiresContinuation)
        }
        for request in ["Я люблю играть в игры", "Можешь научить меня играть в Motor Coast", "Play piano"] {
            XCTAssertFalse(GameTaskContinuationPolicy(userRequest: request).requiresContinuation)
        }
        policy.recordCompletedPlan(plan(), result: report(seconds: 1))
        policy.recordObservation()
        XCTAssertEqual(policy.terminalDecision(objectiveVerified: true), .continueTask)
        XCTAssertEqual(policy.terminalDecision(blocked: true), .reportBlocked)
    }

    func testFinishLineRequiresFreshObservedObjectiveEvidence() {
        var policy = GameTaskContinuationPolicy(userRequest: "Доедь до финиша в этой игре")
        XCTAssertEqual(policy.intent, .objective)
        policy.recordCompletedPlan(plan(), result: report(seconds: 1))
        XCTAssertEqual(policy.terminalDecision(objectiveVerified: true), .needsObservation)
        policy.recordObservation()
        XCTAssertEqual(policy.terminalDecision(), .continueTask,
                       "A screenshot existing is not evidence that the finish line was reached")
        XCTAssertEqual(policy.terminalDecision(objectiveVerified: true), .allowFinal)
    }

    func testRepeatedTextOnlyFinalsStopHonestlyInsteadOfSpendingForever() {
        var policy = GameTaskContinuationPolicy(userRequest: "Поиграй в игру")
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        policy.recordObservation() // Another screenshot is not native progress.
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        XCTAssertEqual(policy.terminalDecision(), .stopNoProgress)
    }

    func testActualInputResetsNoProgressButStatusAndReleaseDoNot() {
        var policy = GameTaskContinuationPolicy(userRequest: "Play Motor Coast")
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        XCTAssertFalse(policy.recordCompletedPlan(.init(action: .status), result: report(seconds: 100)))
        XCTAssertFalse(policy.recordCompletedPlan(.init(action: .release), result: report(seconds: 100)))
        XCTAssertEqual(policy.noProgressFinalCount, 2)
        XCTAssertTrue(policy.recordCompletedPlan(plan(), result: report(seconds: 0.5)))
        XCTAssertEqual(policy.noProgressFinalCount, 0)
        policy.recordObservation()
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
    }

    func testNeutralRejectedAndMalformedReportsCannotCreateGameplayProgress() {
        var policy = GameTaskContinuationPolicy(userRequest: "Поиграй в игру 10 секунд")
        for invalid in [report(seconds: 2, downs: 0), report(seconds: 0), "{}", "not json",
                        #"{"status":"stopped","scope":"input_lease","keyDownCount":1,"controlledSeconds":2}"#,
                        #"{"status":"completed","scope":"task","keyDownCount":1,"controlledSeconds":2}"#] {
            XCTAssertFalse(policy.recordCompletedPlan(plan(), result: invalid))
        }
        XCTAssertEqual(policy.completedPlanCount, 0)
        XCTAssertEqual(policy.controlledSeconds, 0)
        XCTAssertEqual(policy.remainingControlSeconds, 10)
    }

    func testSingleKeyRequestRequiresObservationWithoutInventingLongerGameplay() {
        var policy = GameTaskContinuationPolicy(userRequest: "В игре нажми W на секунду")
        XCTAssertEqual(policy.intent, .singlePlan)
        policy.recordCompletedPlan(plan(), result: report(seconds: 1))
        XCTAssertEqual(policy.terminalDecision(), .needsObservation)
        policy.recordObservation()
        XCTAssertEqual(policy.terminalDecision(), .allowFinal)
    }

    func testAdviceLaunchAndUnrelatedDrivingPhrasesDoNotStartAnOpenEndedTask() {
        for text in ["Как играть в Motor Coast?", "How do I drive in this game?",
                     "Open Motor Coast", "Запусти игру Motor Coast", "Show files in Google Drive",
                     "Move this game folder", "Play this song"] {
            var policy = GameTaskContinuationPolicy(userRequest: text)
            XCTAssertFalse(policy.requiresContinuation, text)
            XCTAssertEqual(policy.terminalDecision(), .allowFinal, text)
        }
    }

    func testDurationUnitsAreIndependentOfKeyLeaseAndSupportRussianDecimals() {
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Поиграй в игру 1,5 минуты"), .duration(90))
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Play Motor Coast for 2 minutes"), .duration(120))
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Drive for 1 hour"), .duration(3600))
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Play Motor Coast version 2.1"), .untilStopped)
    }

    private func plan() -> GameInputRequest {
        .init(targetBundleID: "test.game", roles: [.init(role: .speed, keys: ["W"], durationSeconds: 3)])
    }
    private func report(seconds: Double, downs: Int = 1) -> String {
        let object: [String: Any] = ["status": "completed", "scope": "input_lease",
            "keyDownCount": downs, "controlledSeconds": seconds]
        return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }
}
