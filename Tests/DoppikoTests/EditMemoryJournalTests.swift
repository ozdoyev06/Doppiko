import Foundation
import XCTest
@testable import Doppiko

final class EditMemoryJournalTests: XCTestCase {
    func testDeleteThenTypeChainPreservesOriginalValueAndCheckpointID() throws {
        var memory = ConversationMemory()
        let task = UUID(), original = "  Original\n\tСәлем 👩🏽‍💻\n"
        let id = try XCTUnwrap(memory.beginEdit(checkpoint(before:original,task:task)))
        memory.finishEdit(id:id,after:"",verified:true)
        var typing = checkpoint(before:"",task:task)
        typing.intendedAfter = "Replacement"
        let coalesced = try XCTUnwrap(memory.beginEdit(typing))
        XCTAssertEqual(coalesced,id)
        XCTAssertEqual(memory.edits.count,1)
        XCTAssertEqual(Array(try XCTUnwrap(memory.edit(id:id)).before.utf8),Array(original.utf8))
        XCTAssertNil(memory.edit(id:id)?.after)
        XCTAssertFalse(try XCTUnwrap(memory.edit(id:id)).hasVerifiedAfter)
        memory.finishEdit(id:id,after:"Actually inserted replacement",verified:true)
        XCTAssertEqual(memory.edit(id:id)?.after,"Actually inserted replacement")
        XCTAssertNil(memory.edit(id:id)?.intendedAfter)
    }

    func testDifferentTasksFieldsAndLabelOnlyIdentityNeverCoalesce() throws {
        for scenario in 0..<5 {
            var memory = ConversationMemory()
            let task = UUID()
            var first = checkpoint(before:"A",task:scenario == 2 ? nil : task)
            var next = checkpoint(before:"B",task:scenario == 2 ? nil : task)
            if scenario == 0 { next.taskID = UUID() }
            if scenario == 1 { next.elementID = "other-field" }
            if scenario == 3 { first.elementID = ""; next.elementID = ""; first.elementLabel = "Name"; next.elementLabel = "Name" }
            if scenario == 4 { first.source = "model_visual"; next.source = "model_visual" }
            let id = try XCTUnwrap(memory.beginEdit(first))
            memory.finishEdit(id:id,after:"B",verified:true)
            XCTAssertNotEqual(try XCTUnwrap(memory.beginEdit(next)),id)
            XCTAssertEqual(memory.edits.count,2)
        }
    }

    func testUnverifiedAfterCannotJustifyJoiningTheNextEdit() throws {
        var memory = ConversationMemory()
        let task = UUID()
        let id = try XCTUnwrap(memory.beginEdit(checkpoint(before:"A",task:task)))
        memory.finishEdit(id:id,after:"B",verified:false)
        XCTAssertNotEqual(try XCTUnwrap(memory.beginEdit(checkpoint(before:"B",task:task))),id)
        XCTAssertEqual(memory.edits.count,2)
    }

    func testOnlyByteIdenticalVerifiedNoOpIsRemoved() throws {
        var memory = ConversationMemory()
        let task = UUID(), decomposed = "Cafe\u{301}", composed = "Café"
        XCTAssertEqual(decomposed,composed)
        let id = try XCTUnwrap(memory.beginEdit(checkpoint(before:decomposed,task:task)))
        memory.finishEdit(id:id,after:composed,verified:true)
        XCTAssertEqual(memory.edits.count,1)
        XCTAssertNotEqual(try XCTUnwrap(memory.beginEdit(checkpoint(before:decomposed,task:task))),id)
        var unchanged = ConversationMemory()
        let unchangedID = try XCTUnwrap(unchanged.beginEdit(checkpoint(before:" \nA\t")))
        unchanged.finishEdit(id:unchangedID,after:" \nA\t",verified:true)
        XCTAssertTrue(unchanged.edits.isEmpty)
    }

    func testRecallRoundTripPreservesExactWhitespaceAndUnicode() throws {
        var memory = ConversationMemory()
        memory.rememberRequest("Keep working in Editor")
        let text = "  First\r\n\tСәлем\nCafe\u{301} 👩🏽‍💻  "
        let id = try XCTUnwrap(memory.beginEdit(checkpoint(before:text)))
        let decoded = try JSONDecoder().decode(ConversationMemory.self,from:JSONEncoder().encode(memory))
        XCTAssertEqual(decoded,memory)
        let json = try XCTUnwrap(decoded.recallEdit(id:id))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any])
        XCTAssertEqual(Array(try XCTUnwrap(fields["before"] as? String).utf8),Array(text.utf8))
        XCTAssertEqual(fields["requiresCurrentScreenAndFieldValidation"] as? Bool,true)
        XCTAssertEqual(fields["canRestoreExactly"] as? Bool,true)
        XCTAssertLessThanOrEqual(json.utf8.count,10_000)
    }

    func testLongDocumentKeepsTheExactSelectedOldTextWithoutCallingItAFullBackup() throws {
        var memory = ConversationMemory()
        var item = checkpoint(before:String(repeating:"x",count:5_000))
        item.selectedBefore = "  Selected original\n"
        let id = try XCTUnwrap(memory.beginEdit(item))
        let saved = try XCTUnwrap(memory.edit(id:id))
        XCTAssertFalse(saved.canRestoreExactly)
        XCTAssertEqual(saved.selectedBefore,"  Selected original\n")
        XCTAssertTrue(memory.editPrompt(query:"restore").contains("Selected original"))
        let recall = try XCTUnwrap(memory.recallEdit(id:id))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(recall.utf8)) as? [String:Any])
        XCTAssertEqual(object["selected_before"] as? String,"  Selected original\n")
        XCTAssertEqual(object["beforeIsComplete"] as? Bool,false)
    }
    func testRecallKeepsAnEntireFourByteUnicodeValue() throws {
        var memory = ConversationMemory()
        let original = String(repeating:"🪷",count:4_000)
        let id = try XCTUnwrap(memory.beginEdit(checkpoint(before:original)))
        let json = try XCTUnwrap(memory.recallEdit(id:id))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any])
        XCTAssertTrue(try XCTUnwrap(fields["before"] as? String).utf8.elementsEqual(original.utf8))
    }
    func testLegacySummaryWithoutEditJournalStillDecodes() throws {
        let legacy = try JSONSerialization.data(withJSONObject:["requests":["Keep this task"],"actions":["Earlier action"],"outcomes":["Earlier answer"]])
        let memory = try JSONDecoder().decode(ConversationMemory.self,from:legacy)
        XCTAssertTrue(memory.edits.isEmpty)
        XCTAssertTrue(memory.prompt.contains("Keep this task"))
        XCTAssertTrue(memory.editPrompt(query:"restore").isEmpty)
    }

    func testJournalAndPromptStayBoundedAndQuerySelectsRelevantApp() throws {
        var memory = ConversationMemory()
        var relevantID: UUID?
        for index in 0..<30 {
            var value = checkpoint(before:"BEGIN" + String(repeating:"x",count:1_000) + "END")
            value.appName = "Editor\(index)"
            value.createdAt = Date(timeIntervalSince1970:1_700_000_000 + Double(index))
            let id = memory.beginEdit(value)
            if index == 8 { relevantID = id }
        }
        XCTAssertEqual(memory.edits.count,24)
        let prompt = memory.editPrompt(query:"Верни прежний текст в Editor8")
        XCTAssertTrue(prompt.contains(try XCTUnwrap(relevantID).uuidString))
        XCTAssertFalse(prompt.contains(String(repeating:"x",count:101)))
        XCTAssertTrue(prompt.contains("read_screen"))
        XCTAssertTrue(prompt.contains("edit_memory"))
        XCTAssertLessThanOrEqual(prompt.count,2_400)
        XCTAssertLessThanOrEqual(memory.editPrompt(query:"return previous text").count,2_400)
        XCTAssertFalse(memory.prompt.contains("before_preview"))
        XCTAssertEqual(memory.bounded.edits.count,24)
    }

    func testLongOriginalRemainsAnIncompleteFragmentEvenIfAfterMatchesItsPrefix() throws {
        var memory = ConversationMemory()
        let id = try XCTUnwrap(memory.beginEdit(checkpoint(before:String(repeating:"x",count:5_000))))
        memory.finishEdit(id:id,after:String(repeating:"x",count:4_000),verified:true)
        let saved = try XCTUnwrap(memory.edit(id:id))
        XCTAssertEqual(saved.before.count,4_000)
        XCTAssertFalse(saved.beforeIsComplete)
        XCTAssertFalse(saved.canRestoreExactly)
        XCTAssertTrue(saved.status.contains("fragment"))
        XCTAssertNotNil(memory.recallEdit(id:id))
    }

    func testSensitiveAfterValueDropsTheWholeCheckpoint() throws {
        var memory = ConversationMemory()
        let id = try XCTUnwrap(memory.beginEdit(checkpoint(before:"Ordinary text")))
        let secret = "sk-proj-" + String(repeating:"a",count:40)
        memory.finishEdit(id:id,after:secret,verified:true)
        XCTAssertNil(memory.edit(id:id))
        XCTAssertTrue(memory.edits.isEmpty)
        XCTAssertNil(memory.beginEdit(checkpoint(before:secret)))
    }

    private func checkpoint(before: String, task: UUID? = nil) -> EditCheckpoint {
        EditCheckpoint(taskID:task,appBundleID:"com.example.editor",appName:"Editor",windowTitle:"Document",
                       elementID:"body",before:before,createdAt:Date(timeIntervalSince1970:1_700_000_000))
    }
}
