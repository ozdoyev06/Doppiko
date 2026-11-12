import XCTest
@testable import Doppiko

final class CommandLineTests: XCTestCase {
    func testUnknownDiagnosticCannotStartAnotherGUI() {
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--nonexistent-check"]))
    }
    func testTwoDiagnosticModesCannotRunTogether() {
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--driver-smoke", "--gesture-smoke"]))
    }
    func testSnapshotNeedsDirectoryButNormalLaunchNeedsNoArguments() {
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--snapshot"]))
        XCTAssertNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--snapshot", "/tmp/doppiko-qa"]))
        XCTAssertNil(DoppikoCommandLine.validationError(arguments: ["Doppiko"]))
    }
    func testHotkeyLaunchIsAQuietGUIFlagRatherThanADiagnostic() {
        XCTAssertNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--hotkey-launch"]))
        XCTAssertTrue(DoppikoCommandLine.guiLaunchOptions.contains("--hotkey-launch"))
        XCTAssertFalse(DoppikoCommandLine.diagnosticModes.contains("--hotkey-launch"))
    }
    func testHotkeyLaunchCannotMixWithDiagnosticsOrRepeat() {
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--hotkey-launch", "--model-smoke"]))
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--hotkey-launch", "--hotkey-launch"]))
    }
    func testVisionSmokeIsExplicitAndCannotMixWithAnotherMode() {
        XCTAssertNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--vision-smoke"]))
        XCTAssertTrue(DoppikoCommandLine.diagnosticModes.contains("--vision-smoke"))
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--vision-smoke", "--model-smoke"]))
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--vision-smoke", "--hotkey-launch"]))
    }
}
