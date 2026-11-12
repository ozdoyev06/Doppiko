import Foundation
import XCTest
@testable import Doppiko

final class EditCheckpointTests: XCTestCase {
    func testCompleteFieldValuesPreserveWhitespaceMultilineAndUnicode() throws {
        let before = "  First line\n\tКазахша: Сәлем 👩🏽‍💻\nCafe\u{301}\r\n  "
        let after = "\n  Changed\tvalue\n"
        let original = EditCheckpoint(appBundleID:"com.example.editor", elementID:"body", before:before, after:after, afterIsVerified:true)
        let stored = try XCTUnwrap(EditCheckpointPolicy.normalized(original))
        XCTAssertEqual(Array(stored.before.utf8),Array(before.utf8))
        XCTAssertEqual(Array(try XCTUnwrap(stored.after).utf8),Array(after.utf8))
        XCTAssertTrue(stored.canRestoreExactly)
        XCTAssertTrue(stored.hasVerifiedAfter)
        XCTAssertTrue(stored.status.contains("observed"))
    }

    func testSecureFieldsAndKnownCredentialFormatsAreNotRetained() {
        XCTAssertNil(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",elementRole:"AXSecureTextField",before:"ordinary")))
        XCTAssertNil(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",elementLabel:"Password",before:"ordinary")))
        XCTAssertNil(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",before:"ordinary"),isSecure:true))
        let key = "sk-proj-" + String(repeating:"a",count:40)
        for secret in [key, "Authorization: Basic dGVzdDpzZWNyZXQ=", "{\"api_key\":\"hidden-value\"}", "token=hidden-value"] {
            XCTAssertNil(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",before:secret)))
            XCTAssertNil(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",before:"old",after:secret)))
            XCTAssertNil(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",before:"old",intendedAfter:secret)))
        }
    }

    func testOversizedValuesAreMarkedAsFragmentsAndNeverExact() throws {
        let text = String(repeating:"я",count:4_001)
        let stored = try XCTUnwrap(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",before:text,after:text,afterIsVerified:true)))
        XCTAssertEqual(stored.before.count,4_000)
        XCTAssertFalse(stored.beforeIsComplete)
        XCTAssertFalse(stored.canRestoreExactly)
        XCTAssertFalse(stored.afterIsVerified)
        XCTAssertTrue(stored.status.contains("fragment"))
    }

    func testIntendedTypingDoesNotBecomeAnObservedFieldValue() throws {
        let stored = try XCTUnwrap(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",before:"Original",intendedAfter:"Inserted text",afterIsVerified:true)))
        XCTAssertNil(stored.after)
        XCTAssertFalse(stored.afterIsVerified)
        XCTAssertFalse(stored.hasVerifiedAfter)
        XCTAssertTrue(stored.status.contains("intended_change_only_not_verified"))
        let emptyObserved = try XCTUnwrap(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",before:"Original",after:"",afterIsVerified:true)))
        XCTAssertEqual(emptyObserved.after,"")
        XCTAssertTrue(emptyObserved.hasVerifiedAfter)
    }

    func testVisualEstimatesAndUnidentifiedFieldsNeverClaimExactTargetRecovery() throws {
        let visual = try XCTUnwrap(EditCheckpointPolicy.normalized(EditCheckpoint(appName:"Editor",before:"Visually read",source:"model_visual")))
        XCTAssertFalse(visual.canRestoreExactly)
        XCTAssertNil(visual.matchingKey)
        let identified = EditCheckpoint(appBundleID:"com.example.editor",windowTitle:"Document",elementID:"body",before:"Old")
        var another = identified; another.before = "New"
        XCTAssertEqual(identified.matchingKey,another.matchingKey)
        another.windowTitle = "Other document"
        XCTAssertNotEqual(identified.matchingKey,another.matchingKey)
    }

    func testCodableRoundTripAndLegacyMissingFieldsRemainConservative() throws {
        let original = EditCheckpoint(taskID:UUID(),appBundleID:"com.example.editor",appName:"Editor",windowTitle:"Document",
                                      elementID:"body",before:"  Before\n",after:"After",intendedAfter:"Typed",afterIsVerified:true,
                                      createdAt:Date(timeIntervalSince1970:1_700_000_000))
        XCTAssertEqual(try JSONDecoder().decode(EditCheckpoint.self,from:JSONEncoder().encode(original)),original)
        let old = try JSONSerialization.data(withJSONObject:["appName":"Editor","before":"Old value","intendedAfter":"New value"])
        let decoded = try JSONDecoder().decode(EditCheckpoint.self,from:old)
        XCTAssertNil(decoded.taskID)
        XCTAssertFalse(decoded.beforeIsComplete)
        XCTAssertFalse(decoded.afterIsVerified)
        XCTAssertFalse(decoded.canRestoreExactly)
        XCTAssertEqual(decoded.source,"model_visual")
    }

    func testJournalCapKeepsNewestRevisionsAndDoesNotSortEqualDatesByUUID() {
        let date = Date(timeIntervalSince1970:1_700_000_000)
        var values = (0..<30).map { EditCheckpoint(appName:"Editor",elementID:"field\($0)",before:"Value \($0)",createdAt:date) }
        var revision = values[29]; revision.after = "Observed latest"; revision.afterIsVerified = true
        values.append(revision)
        let kept = EditCheckpointPolicy.bounded(values)
        XCTAssertEqual(kept.count,24)
        XCTAssertEqual(kept.first?.elementID,"field6")
        XCTAssertEqual(kept.last?.after,"Observed latest")
        XCTAssertEqual(Set(kept.map(\.id)).count,24)
    }
}
