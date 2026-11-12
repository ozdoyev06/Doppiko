import ApplicationServices
import CoreGraphics
import XCTest
@testable import Doppiko

final class IndependentInputTests: XCTestCase {
    func testOnlyAnEnabledSupportedControlCanBecomeAnIndependentPress() {
        let press: Set<String> = [kAXPressAction]
        XCTAssertEqual(plan(role: "AXButton", actions: press), .press)
        XCTAssertEqual(plan(role: "AXLink", actions: press), .press)
        XCTAssertEqual(plan(role: "AXWindow", actions: press), .unsupported)
        XCTAssertEqual(plan(role: "AXGroup", actions: press), .unsupported)
        XCTAssertEqual(plan(role: "AXButton", actions: []), .unsupported)
        XCTAssertEqual(plan(role: "AXButton", actions: press, enabled: false), .unsupported)
        XCTAssertEqual(plan(role: "AXButton", actions: press, protected: true), .unsupported)
        XCTAssertEqual(plan(role: "AXButton", actions: press, count: 2), .unsupported,
                       "An AXPress twice is not a coordinate double click")
        XCTAssertEqual(plan(role: "AXButton", actions: press, button: .center), .unsupported)
    }

    func testTextFocusAndContextMenuAreDistinctFromClickOrCaretPositioning() {
        XCTAssertEqual(plan(role: "AXTextField", actions: [], focus: true), .focusText)
        XCTAssertEqual(plan(role: "AXTextArea", actions: [], focus: false), .unsupported)
        XCTAssertEqual(plan(role: "AXTextField", actions: [], protected: true, focus: true), .unsupported)
        XCTAssertEqual(plan(role: "AXButton", actions: [kAXPressAction], button: .right), .unsupported)
        XCTAssertEqual(plan(role: "AXButton", actions: [kAXShowMenuAction], button: .right), .showMenu)
        XCTAssertTrue(IndependentClickOutcome.textFocused(processID: 123).toolResult.contains("NOT positioned"))
    }

    func testEverySuccessfulClickKindActivatesItsActualOwnerInsteadOfTheOldFrontApp() {
        let outcomes: [IndependentClickOutcome] = [.activated(processID: 301), .menuShown(processID: 302),
                                                   .textFocused(processID: 303)]
        for (outcome, target) in zip(outcomes, [pid_t(301), 302, 303]) {
            XCTAssertEqual(IndependentInputPolicy.activationProcessID(for: outcome, frontmostProcessID: 111), target)
            XCTAssertEqual(IndependentInputPolicy.activationProcessID(for: outcome, frontmostProcessID: nil), target)
            XCTAssertNil(IndependentInputPolicy.activationProcessID(for: outcome, frontmostProcessID: target),
                         "An already active owner must keep its current editor/key focus")
        }
    }

    func testActivationWaitConfirmsOwnerAndDoesNotStealFocusFromAnAppOpenedByTheAction() {
        let wait = IndependentActivationWait(outcome: .activated(processID: 301),
            originalFrontmostProcessID: 111, ownProcessID: 999, startedAt: 10)
        XCTAssertEqual(wait.observe(frontmostProcessID: 111, now: 10.01), .waiting)
        XCTAssertEqual(wait.observe(frontmostProcessID: 301, now: 10.10), .ready)
        XCTAssertEqual(wait.observe(frontmostProcessID: 444, now: 10.10), .foregroundChanged)
        XCTAssertEqual(wait.observe(frontmostProcessID: 111, now: 10.66), .timedOut)
        XCTAssertEqual(wait.observe(frontmostProcessID: 301, now: 10.66), .ready,
                       "Actual confirmed focus wins over a delayed timer tick")
    }

    func testMenuAndTextFocusRequireTheSameConfirmedOwnerAndBatchInputStopsOnFocusLoss() {
        for outcome in [IndependentClickOutcome.menuShown(processID: 302), .textFocused(processID: 302)] {
            let wait = IndependentActivationWait(outcome: outcome, originalFrontmostProcessID: 111,
                ownProcessID: 999, startedAt: 0)
            XCTAssertEqual(wait.observe(frontmostProcessID: 302, now: 0), .ready)
            XCTAssertEqual(wait.observe(frontmostProcessID: 999, now: 0.1), .waiting)
            XCTAssertEqual(wait.observe(frontmostProcessID: nil, now: 0.7), .timedOut)
        }
        XCTAssertTrue(IndependentInputPolicy.keyboardTargetIsValid(expectedProcessID: 302, frontmostProcessID: 302))
        XCTAssertFalse(IndependentInputPolicy.keyboardTargetIsValid(expectedProcessID: 302, frontmostProcessID: 111))
        XCTAssertFalse(IndependentInputPolicy.keyboardTargetIsValid(expectedProcessID: 302, frontmostProcessID: nil))
        XCTAssertTrue(IndependentInputPolicy.keyboardTargetIsValid(expectedProcessID: nil, frontmostProcessID: 111),
                      "A new task or explicit open_app must not inherit the previous batch target")
    }

    func testAccessibleScrollRespectsTheDeclaredRangeAndRejectsInvalidMetadata() {
        XCTAssertEqual(IndependentInputPolicy.scrollValue(current: 0.9, minimum: 0, maximum: 1, delta: 1200), 1)
        XCTAssertEqual(IndependentInputPolicy.scrollValue(current: 0.1, minimum: 0, maximum: 1, delta: -1200), 0)
        XCTAssertEqual(IndependentInputPolicy.scrollValue(current: 50, minimum: 10, maximum: 90, delta: 100), 54)
        for delta in [0, Int.min, Int.max, 1201] {
            XCTAssertNil(IndependentInputPolicy.scrollValue(current: 0.5, minimum: 0, maximum: 1, delta: delta))
        }
        for bounds in [(Double.nan, 1.0), (0.0, Double.infinity), (1.0, 1.0), (2.0, 1.0)] {
            XCTAssertNil(IndependentInputPolicy.scrollValue(current: 0.5, minimum: bounds.0, maximum: bounds.1, delta: 10))
        }
    }

    private func plan(role: String, actions: Set<String>, enabled: Bool = true, protected: Bool = false,
                      focus: Bool = false, button: CGMouseButton = .left, count: Int = 1) -> IndependentClickPlan {
        IndependentInputPolicy.clickPlan(role: role, actions: actions, enabled: enabled, protected: protected,
                                         focusSettable: focus, button: button, count: count)
    }
}
