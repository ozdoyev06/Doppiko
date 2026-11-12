import XCTest
@testable import Doppiko

final class CommandLineTests: XCTestCase {
    func testEditMemoryFixtureIsAnExplicitIsolatedDiagnostic() {
        XCTAssertNil(DoppikoCommandLine.validationError(arguments:["Doppiko","--edit-memory-smoke"]))
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments:["Doppiko","--edit-memory-fixture"]))
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments:["Doppiko","--edit-memory-fixture","arbitrary"]))
        XCTAssertNil(DoppikoCommandLine.validationError(arguments:["Doppiko","--edit-memory-fixture",UUID().uuidString]))
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments:["Doppiko","--edit-memory-smoke","--hotkey-launch"]))
    }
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
    func testTrailSmokeIsExplicitAndCannotMixWithAnotherMode() {
        XCTAssertNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--trail-smoke"]))
        XCTAssertTrue(DoppikoCommandLine.diagnosticModes.contains("--trail-smoke"))
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--trail-smoke", "--model-smoke"]))
        XCTAssertNotNil(DoppikoCommandLine.validationError(arguments: ["Doppiko", "--trail-smoke", "--hotkey-launch"]))
    }
}
