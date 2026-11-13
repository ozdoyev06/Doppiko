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

    func testFractionalControlTimeCompletesWithoutAnExtraPlanForRoundingError() {
        var policy = GameTaskContinuationPolicy(userRequest: "Play this game for 1 second")
        for _ in 0..<10 {
            XCTAssertTrue(policy.recordCompletedPlan(plan(), result: report(seconds: 0.1)))
            policy.recordObservation()
        }
        XCTAssertEqual(policy.remainingControlSeconds, 0)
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

    func testRepeatedTextOnlyFinalsRecoverBeforeStoppingUnfinished() {
        var policy = GameTaskContinuationPolicy(userRequest: "Поиграй в игру")
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        policy.recordObservation() // Another screenshot is not native progress.
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        XCTAssertEqual(policy.terminalDecision(), .recoverTask)
        XCTAssertEqual(policy.recoveryAttemptCount, 1)
        XCTAssertTrue(policy.continuationHint.contains("change the failed approach"))
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        XCTAssertEqual(policy.terminalDecision(), .stopNoProgress)
    }

    func testBookkeepingAndPrematureFinalStallsShareRecoveryAllowance() {
        var policy = GameTaskContinuationPolicy(userRequest: "Play Motor Coast")
        XCTAssertEqual(policy.stalledRoundDecision(), .recoverTask)
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
        XCTAssertEqual(policy.terminalDecision(), .stopNoProgress)
        XCTAssertTrue(policy.recordCompletedPlan(plan(), result: report(seconds: 1)))
        XCTAssertEqual(policy.recoveryAttemptCount, 0)
        policy.recordObservation()
        XCTAssertEqual(policy.stalledRoundDecision(), .recoverTask)
        XCTAssertEqual(policy.stalledRoundDecision(), .stopNoProgress)
    }

    func testCheckpointIsBoundToANewObservedPlanAndDoesNotManufactureProgress() {
        var policy = GameTaskContinuationPolicy(userRequest: "Доедь до финиша в игре")
        XCTAssertFalse(policy.recordCheckpoint(observation: "A finish line is visible"))
        XCTAssertTrue(policy.recordCompletedPlan(plan(), result: report(seconds: 1)))
        XCTAssertFalse(policy.recordCheckpoint(observation: "I drove"))
        policy.recordObservation()
        XCTAssertFalse(policy.recordCheckpoint(observation: "  \n"))
        XCTAssertTrue(policy.recordCheckpoint(observation: "The car is now past the first bend"))
        XCTAssertFalse(policy.recordCheckpoint(observation: "A newer note about the same frame"))
        XCTAssertEqual(policy.lastCheckpoint, "The car is now past the first bend")
        XCTAssertEqual(policy.completedPlanCount, 1)
        XCTAssertEqual(policy.controlledSeconds, 1)
        XCTAssertEqual(policy.terminalDecision(), .continueTask,
                       "A model-read progress checkpoint is not objective completion")
        XCTAssertEqual(policy.stalledRoundDecision(), .recoverTask)
        policy.recordObservation()
        XCTAssertFalse(policy.recordCheckpoint(observation: "Repeating an observation cannot reset recovery"))
        XCTAssertEqual(policy.stalledRoundDecision(), .stopNoProgress)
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
        for invalid in [report(seconds: 2, downs: 0), report(seconds: 0), report(seconds: 30), "{}", "not json",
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

    func testMultiHourRequestsSupportDigitsSpeechAndDurationRanges() {
        for (request, duration) in [
            ("Play this game for 4 hours", 14_400.0),
            ("Играй в Motor Coast 4 часа", 14_400),
            ("Поиграй в игру 4 ч.", 14_400),
            ("Поиграй в игру три часа", 10_800),
            ("Играй в эту игру четыре часа", 14_400),
            ("Play this game for three to four hours", 14_400),
            ("Играй в эту игру 3–4 часа", 14_400),
            ("Играй в эту игру от трёх до четырёх часов", 14_400)
        ] {
            XCTAssertEqual(GameTaskContinuationPolicy.intent(for: request), .duration(duration), request)
        }
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Поиграй в игру из 4 частей"), .untilStopped,
                       "A word beginning with час is not automatically an hour unit")
    }

    func testFourHourTaskCanAdvanceThroughThousandsOfShortObservedPlans() {
        var policy = GameTaskContinuationPolicy(userRequest: "Играй в эту игру 4 часа")
        let request = plan()
        let nativeReport = report(seconds: 3)
        for index in 0..<4_800 {
            XCTAssertTrue(policy.recordCompletedPlan(request, result: nativeReport))
            policy.recordObservation()
            if index % 100 == 0 {
                XCTAssertTrue(policy.recordCheckpoint(observation: "Observed driving segment \(index + 1); continue toward the original duration"))
            }
            XCTAssertEqual(policy.terminalDecision(), index == 4_799 ? .allowFinal : .continueTask,
                           "A healthy long session has no implicit model-round ceiling")
        }
        XCTAssertEqual(policy.completedPlanCount, 4_800)
        XCTAssertEqual(policy.controlledSeconds, 14_400)
        XCTAssertEqual(policy.remainingControlSeconds, 0)
        XCTAssertEqual(policy.recoveryAttemptCount, 0)
    }

    func testObservationsDuringAnInputPauseCannotConsumeRemainingHours() {
        var policy = GameTaskContinuationPolicy(userRequest: "Play this game for four hours")
        XCTAssertTrue(policy.recordCompletedPlan(plan(), result: report(seconds: 3)))
        for _ in 0..<4_800 { policy.recordObservation() }
        XCTAssertEqual(policy.controlledSeconds, 3)
        XCTAssertEqual(policy.remainingControlSeconds, 14_397)
        XCTAssertEqual(policy.terminalDecision(), .continueTask)
    }

    func testRussianRequestsRecognizeObjectiveGrammar() {
        for text in ["Можешь пройти эту игру", "Хочу чтобы ты прошёл эту игру",
                     "Нужно доехать до финиша на машине", "Доведи машину до финиша",
                     "Доберись до цели в игре", "Победи в этой игре"] {
            XCTAssertEqual(GameTaskContinuationPolicy.intent(for: text), .objective, text)
        }
        for text in ["Хочу чтобы ты играл в Motor Coast", "Можешь управлять машиной в игре"] {
            XCTAssertEqual(GameTaskContinuationPolicy.intent(for: text), .untilStopped, text)
        }
        for text in ["Можешь научить меня пройти игру", "Can you teach me how to play this game?",
                     "Я люблю проходить игры", "Не играй в эту игру"] {
            XCTAssertEqual(GameTaskContinuationPolicy.intent(for: text), .none, text)
        }
    }

    func testTaskLifetimeDoesNotComeFromMentionedInputPulseDuration() {
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Играй в игру по 1 секунде пока я не скажу стоп"), .untilStopped)
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Play this game with 1 second key presses until I stop"), .untilStopped)
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Играй в игру по 1 секунде в течение 30 секунд"), .duration(30))
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Play this game using 1 second pulses for 30 seconds"), .duration(30))
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: "Играй в игру по 1 секунде"), .untilStopped)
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
