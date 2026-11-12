import XCTest
@testable import Doppiko

final class CalculatorInputTests: XCTestCase {
    @MainActor
    func testDecimalExpressionUsesIndividualKeypadKeys() async throws {
        XCTAssertEqual(try DesktopController.calculatorKeyCodes(for: "0.1+2.3="), [82, 65, 83, 69, 84, 65, 85, 81])
        XCTAssertEqual(try DesktopController.calculatorKeyCodes(for: "5 + 5 ="), [87, 69, 87, 81])
    }

    @MainActor
    func testLocalizedOperatorsAndWhitespaceAreNormalized() async throws {
        XCTAssertEqual(try DesktopController.calculatorKeyCodes(for: " 9 ÷ 3 × 2 − 1,5 =\t\n"), [92, 75, 85, 67, 84, 78, 83, 65, 87, 81])
        XCTAssertEqual(try DesktopController.calculatorKeyCodes(for: "1234567890"), [83, 84, 85, 86, 87, 88, 89, 91, 92, 82])
    }

    @MainActor
    func testUnsupportedOrOversizedInputIsRejectedAsOneExpression() async {
        for text in ["", " \t\n", "5 + five =", "2+2=hello", "sin(2)", String(repeating: "5", count: 129)] {
            XCTAssertThrowsError(try DesktopController.calculatorKeyCodes(for: text))
        }
    }
}
