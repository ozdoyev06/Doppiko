import CoreGraphics
import Foundation
import XCTest
@testable import Doppiko

final class ActivationChordTests: XCTestCase {
    func testEachChoiceRequiresItsOwnTwoModifiersAndAllowsExtraFlags() {
        for chord in ActivationChord.allCases {
            XCTAssertTrue(chord.isHeld(in: chord.modifiers))
            XCTAssertTrue(chord.isHeld(in: chord.modifiers.union(.maskAlphaShift)))
            for single in [CGEventFlags.maskControl, .maskAlternate, .maskShift, .maskCommand] {
                XCTAssertFalse(chord.isHeld(in: single))
            }
            for other in ActivationChord.allCases where other != chord {
                XCTAssertFalse(chord.isHeld(in: other.modifiers))
            }
        }
        XCTAssertFalse(ActivationChord.anyModifierHeld(in: .maskAlphaShift))
        XCTAssertTrue(ActivationChord.anyModifierHeld(in: .maskCommand))
    }

    func testStoredChoiceUsesExplicitKeyAndInvalidValuesFallBack() throws {
        let suite = "Doppiko.ActivationChordTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ActivationChord.read(from: defaults), .controlOption)
        defaults.set(ActivationChord.optionShift.rawValue, forKey: ActivationChord.storageKey)
        XCTAssertEqual(ActivationChord.read(from: defaults), .optionShift)
        defaults.set("unsupported-shortcut", forKey: ActivationChord.storageKey)
        XCTAssertEqual(ActivationChord.read(from: defaults), .controlOption)
        let decoded = try JSONDecoder().decode(ActivationChord.self, from: JSONEncoder().encode(ActivationChord.controlShift))
        XCTAssertEqual(decoded, .controlShift)
    }

    func testChangingChordConsumesHeldKeysAndInvalidatesTheOldLaunchCallback() {
        var policy = HotkeyLaunchPolicy()
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 1))
        let oldAttempt = policy.activeAttemptID
        policy.resetAfterChordChange(chordHeld: true)
        XCTAssertNil(policy.activeAttemptID)
        policy.recordLaunchResult(succeeded: false, now: 2, attemptID: oldAttempt)
        XCTAssertFalse(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 10))
        XCTAssertFalse(policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: false, now: 11))
        XCTAssertTrue(policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: false, now: 12))
    }
}
