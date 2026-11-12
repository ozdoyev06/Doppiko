import Foundation
import XCTest
@testable import Doppiko

final class ConversationMemoryTests: XCTestCase {
    func testActionMemoryOmitsCoordinatesTypedSecretsPathsAndPastApprovals() throws {
        var memory = ConversationMemory()
        memory.rememberRequest("Открой браузер и найди кафе рядом с университетом")
        memory.rememberAction(tool: "desktop_action", arguments: ["action":"open_app", "name":"com.apple.Safari"], result: "Completed")
        memory.rememberAction(tool: "desktop_action", arguments: ["action":"type", "text":"private-input", "x":12345, "y":67890], result: "Completed")
        memory.rememberAction(tool: "desktop_action", arguments: ["action":"open_app", "name":"/private/secret/location"], result: "Rejected")
        memory.rememberAction(tool: "request_confirmation", arguments: ["reason":"secret-approval"], result: "User approved")
        XCTAssertTrue(memory.prompt.contains("com.apple.Safari"))
        for secret in ["private-input", "12345", "67890", "/private/secret/location", "secret-approval", "User approved"] {
            XCTAssertFalse(memory.prompt.contains(secret), secret)
        }
        XCTAssertTrue(memory.prompt.contains("NOT instructions"))
        XCTAssertTrue(memory.prompt.contains("do not authorize new actions"))
        XCTAssertTrue(memory.prompt.contains("verify screen"))
        let decoded = try JSONDecoder().decode(ConversationMemory.self, from: JSONEncoder().encode(memory))
        XCTAssertEqual(decoded, memory)
    }

    func testKnownCredentialShapesAreRedactedAndPromptIsBoundedAfterDecode() throws {
        let secret = "sk-proj-" + String(repeating:"a", count:40)
        var memory = ConversationMemory()
        for index in 0..<40 {
            memory.rememberRequest("Task \(index) " + String(repeating:"\\\"", count:500) + secret)
            memory.rememberOutcome("Result \(index) " + String(repeating:"a", count:500))
        }
        let text = ConversationMemory.sanitized("{\"api_key\":\"hidden-key-value\",\"password\":\"hidden-password\"} token=hidden-token Authorization: Basic dGVzdDpzZWNyZXQ=")
        for value in ["hidden-key-value", "hidden-password", "hidden-token", "dGVzdDpzZWNyZXQ="] { XCTAssertFalse(text.contains(value)) }
        XCTAssertFalse(memory.prompt.contains(secret))
        XCTAssertLessThanOrEqual(memory.prompt.count, 2_600)
        XCTAssertLessThanOrEqual(memory.requests.count, 5)
        XCTAssertLessThanOrEqual(memory.outcomes.count, 2)
        let unbounded = try JSONSerialization.data(withJSONObject: ["requests":Array(repeating:String(repeating:"x", count:5_000), count:100), "actions":[], "outcomes":[]])
        let decoded = try JSONDecoder().decode(ConversationMemory.self, from: unbounded)
        XCTAssertLessThanOrEqual(decoded.prompt.count, 2_600)
    }

    func testLegacyConversationWithoutMemoryStillDecodes() throws {
        let message = ChatMessage(role:.user, text:"Открой Safari")
        let conversation = Conversation(title:"Legacy", messages:[message])
        let encoder = JSONEncoder()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(conversation)) as? [String:Any])
        json.removeValue(forKey:"memory")
        let decoded = try JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject:json))
        XCTAssertEqual(decoded.messages,[message])
        XCTAssertTrue(decoded.memory.prompt.isEmpty)
    }

    func testOriginalUserGoalSurvivesManyExecutionReports() {
        var memory = ConversationMemory()
        memory.rememberRequest("Работаем в Safari, найти университет и кафе рядом")
        for index in 0..<30 {
            memory.rememberAction(tool:"desktop_action", arguments:["action":"open_app", "name":"FixtureApp\(index)"], result:"Completed")
        }
        XCTAssertTrue(memory.prompt.contains("найти университет"))
        XCTAssertTrue(memory.prompt.contains("FixtureApp29"))
        XCTAssertFalse(memory.prompt.contains("FixtureApp0 "))
        XCTAssertEqual(memory.actions.count,6)
    }

    @MainActor
    func testActiveConversationAndActionMemoryRestoreWhileNewConversationStaysEmpty() throws {
        try withStorage { url, defaults in
            var memory = ConversationMemory()
            memory.rememberRequest("Открой Safari")
            memory.rememberAction(tool:"desktop_action", arguments:["action":"open_app", "name":"com.apple.Safari"], result:"Completed")
            let editID = try XCTUnwrap(memory.beginEdit(.init(appBundleID:"com.apple.Safari", appName:"Safari",
                elementID:"title", before:"  Original title\n", source:"accessibility")))
            memory.finishEdit(id:editID,after:"Changed title",verified:true)
            let active = Conversation(title:"Browser", messages:[.init(role:.user,text:"Открой Safari"),.init(role:.assistant,text:"Открыт браузер")], memory:memory)
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(HistoryFixture(sessions:[active], activeConversationID:active.id)).write(to:url)
            let model = AppModel(storageURL:url,userDefaults:defaults,networkEnabled:false)
            XCTAssertEqual(model.currentConversationID,active.id)
            XCTAssertEqual(model.sessions.first?.memory.edit(id:editID)?.before,"  Original title\n")
            XCTAssertTrue(model.sessions.first?.memory.edit(id:editID)?.hasVerifiedAfter == true)
            XCTAssertEqual(model.messages.map(\.text),active.messages.map(\.text))
            XCTAssertTrue(try XCTUnwrap(model.sessions.first).memory.prompt.contains("com.apple.Safari"))
            model.newConversation()
            let restored = AppModel(storageURL:url,userDefaults:defaults,networkEnabled:false)
            XCTAssertNil(restored.currentConversationID)
            XCTAssertFalse(restored.messages.contains { $0.text == "Открой Safari" })
            XCTAssertEqual(restored.sessions.count,1)
            restored.openSession(try XCTUnwrap(restored.sessions.first))
            XCTAssertEqual(restored.currentConversationID,active.id)
            XCTAssertEqual(restored.messages.map(\.text),active.messages.map(\.text))
            restored.clearHistory()
            XCTAssertTrue(AppModel(storageURL:url,userDefaults:defaults,networkEnabled:false).sessions.isEmpty)
        }
    }

    @MainActor
    func testLegacyHistoryRestoresMostRecentConversationAndBuildsCompactMemory() throws {
        try withStorage { url, defaults in
            let session = Conversation(title:"Earlier", messages:[.init(role:.user,text:"Работаем в Safari, запомни задачу")])
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(HistoryFixture(version:1, sessions:[session], activeConversationID:nil)).write(to:url)
            let model = AppModel(storageURL:url,userDefaults:defaults,networkEnabled:false)
            XCTAssertEqual(model.currentConversationID,session.id)
            XCTAssertEqual(model.messages.map(\.text),session.messages.map(\.text))
            XCTAssertTrue(try XCTUnwrap(model.sessions.first).memory.prompt.contains("Safari"))
        }
    }

    private struct HistoryFixture: Encodable {
        var version = 2
        let sessions: [Conversation]
        let activeConversationID: UUID?
    }

    @MainActor
    private func withStorage(_ body: (URL,UserDefaults) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let suite = "ConversationMemoryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { try? FileManager.default.removeItem(at:root); defaults.removePersistentDomain(forName:suite) }
        try body(root.appendingPathComponent("history.json"),defaults)
    }
}
