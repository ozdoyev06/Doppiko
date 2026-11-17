import XCTest
@testable import Doppiko

final class GameAgentRequestPolicyTests: XCTestCase {
    @MainActor
    func testFocusedGameKeepsCurrentControlsAndDropsUnrelatedCapabilities() {
        var all: [[String: Any]] = GameInputTools.schemas
        all += AppModel.screenTools
        all += AppModel.tools
        all += AppModel.uiInspectionTools
        all += AppModel.canvasTools
        all += AppModel.editMemoryTools
        all += FileAgentTools.schemas
        all += ApplicationAgent.schemas
        all += AgentTaskState.schemas
        all.append(["type": "web_search"])
        all.append(["type": "computer"])
        let names = Set(GameAgentRequestPolicy.tools(all).compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["game_input", "desktop_action", "read_screen", "read_ui", "app_action", "task_state", "request_confirmation"]))
        XCTAssertFalse(names.contains("file_action"))
        XCTAssertFalse(names.contains("canvas_action"))
        XCTAssertFalse(names.contains("edit_memory"))
        XCTAssertEqual(GameAgentRequestPolicy.tools(all).filter { $0["type"] as? String == "web_search" }.count, 0)
        XCTAssertEqual(GameAgentRequestPolicy.tools(all).filter { $0["type"] as? String == "computer" }.count, 1)
        XCTAssertLessThan(GameAgentRequestPolicy.instructions.utf8.count, 4000)
        XCTAssertEqual(GameAgentRequestPolicy.outputTokens, 2048)
    }

    func testGameContextPreservesGoalAndBindingsWithoutOldArtworkOrUnlimitedHistory() throws {
        let goal = "На трамплине Motor Coast дай газ"
        let context = GameAgentRequestPolicy.context(objective: goal, priorUserRequests: [
            "Нарисуй портрет императора на холсте", "Motor Coast использует W для газа", "В этой игре A/D для поворота", "Спасибо"
        ])
        let data = try JSONSerialization.data(withJSONObject: context, options: [.withoutEscapingSlashes])
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains(goal))
        XCTAssertTrue(text.contains("W для газа"))
        XCTAssertTrue(text.contains("A/D"))
        XCTAssertFalse(text.contains("императора"))
        let long = GameAgentRequestPolicy.context(objective: String(repeating: "g", count: 10000),
            priorUserRequests: (0..<50).map { "Motor Coast " + String(repeating: "x", count: 2000) + String($0) })
        XCTAssertLessThan(try JSONSerialization.data(withJSONObject: long).count, 4000)
    }

    func testMixedTasksRetainFullCapabilities() {
        XCTAssertTrue(GameAgentRequestPolicy.isFocused("Поиграй в Motor Coast на трамплине дай газ"))
        XCTAssertFalse(GameAgentRequestPolicy.isFocused("Играй и сохрани результат в файл"))
        XCTAssertFalse(GameAgentRequestPolicy.isFocused("Play and search for updated controls"))
        XCTAssertFalse(GameAgentRequestPolicy.isFocused("Play then draw the scene"))
    }
}
