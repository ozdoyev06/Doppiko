import XCTest
@testable import Doppiko

final class TextRestoreGuardTests: XCTestCase {
    private func observation(value: String = "New", id: String = "body", app: String = "com.example.editor",
                             complete: Bool = true) -> DesktopTextObservation {
        .init(appBundleID:app, appName:"Editor", windowTitle:"Document", elementRole:"AXTextArea",
              elementID:id, elementLabel:"Body", value:value, selectedText:nil, valueIsComplete:complete)
    }
    private var checkpoint: EditCheckpoint {
        .init(appBundleID:"com.example.editor", appName:"Editor", windowTitle:"Document", elementRole:"AXTextArea",
              elementID:"body", before:"  Old\n", after:"New", afterIsVerified:true)
    }
    func testAChangedFocusDuringRestoreDoesNotMatchTheCapturedTarget() {
        let target = observation()
        XCTAssertTrue(TextRestoreGuard.sameField(target,observation(value:"Partially typed")))
        XCTAssertFalse(TextRestoreGuard.sameField(target,observation(id:"different-field")))
        XCTAssertFalse(TextRestoreGuard.sameField(target,observation(app:"com.example.other")))
        XCTAssertFalse(TextRestoreGuard.sameField(target,nil))
    }
    func testOnlyObservedUnchangedCorrectFieldCanBeRestored() {
        XCTAssertNil(TextRestoreGuard.problem(checkpoint:checkpoint,current:observation()))
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:checkpoint,current:nil))
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:checkpoint,current:observation(value:"User's newer edit")))
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:checkpoint,current:observation(id:"other-body")))
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:checkpoint,current:observation(app:"com.example.other")))
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:checkpoint,current:observation(complete:false)))
    }
    func testPredictionsFragmentsAndVisualEstimatesDoNotBecomeAnAutomaticUndo() {
        var item = checkpoint; item.afterIsVerified = false
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:item,current:observation()))
        item = checkpoint; item.beforeIsComplete = false
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:item,current:observation()))
        item = checkpoint; item.source = "model_visual"
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:item,current:observation()))
    }
    func testEarlierVersionCanBeRestoredAcrossKnownLaterAIEditsButNotManualChanges() {
        let first = checkpoint
        var later = checkpoint
        later.id = UUID(); later.before = "New"; later.after = "Third version"
        XCTAssertNil(TextRestoreGuard.problem(checkpoint:first,current:observation(value:"Third version"),journal:[first,later]))
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:first,current:observation(value:"Manual newer text"),journal:[first,later]))
        later.afterIsVerified = false
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:first,current:observation(value:"Third version"),journal:[first,later]))
    }
    func testCanonicalUnicodeChangesStillCountAsANewerEdit() {
        var item = checkpoint; item.after = "Cafe\u{301}"
        XCTAssertNotNil(TextRestoreGuard.problem(checkpoint:item,current:observation(value:"Café")))
        XCTAssertNil(TextRestoreGuard.problem(checkpoint:item,current:observation(value:"Cafe\u{301}")))
    }
    @MainActor func testSelectionAndCopyDoNotReplaceTheOriginalBackup() {
        XCTAssertFalse(DesktopController.mayEditText(["action":"key","keys":["CMD","A"]]))
        XCTAssertFalse(DesktopController.mayEditText(["action":"key","keys":["CMD","C"]]))
        XCTAssertFalse(DesktopController.mayEditText(["action":"click","x":10,"y":10]))
        XCTAssertTrue(DesktopController.mayEditText(["action":"key","keys":["BACKSPACE"]]))
        XCTAssertTrue(DesktopController.mayEditText(["action":"key","keys":["CMD","V"]]))
        XCTAssertTrue(DesktopController.mayEditText(["action":"type","text":"New value"]))
    }
}
