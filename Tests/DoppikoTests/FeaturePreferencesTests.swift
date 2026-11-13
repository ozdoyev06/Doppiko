import Foundation
import XCTest
@testable import Doppiko

final class FeaturePreferencesTests: XCTestCase {
    @MainActor
    func testFeaturePreferencesSurviveReloadWithoutStartingNetworkOrWakeListener() throws {
        let suite = "Doppiko.FeaturePreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let history = directory.appendingPathComponent("history.json")
        defaults.set(false, forKey: "doppiko.wakeWordEnabled")
        let model = AppModel(storageURL: history, userDefaults: defaults, networkEnabled: false)
        defer { model.shutdown() }
        model.activationChord = .optionShift
        model.cursorPreferences = .init(style: .dot, size: .large, showsCaptions: false, controlMode: .independent)
        model.webSearchEnabled = false
        model.wakeWordEnabled = true
        XCTAssertTrue(defaults.bool(forKey: "doppiko.wakeWordEnabled"))
        XCTAssertEqual(model.mode, .idle)
        XCTAssertFalse(model.microphoneReady)

        let restored = AppModel(storageURL: history, userDefaults: defaults, networkEnabled: false)
        defer { restored.shutdown() }
        XCTAssertEqual(restored.activationChord, .optionShift)
        XCTAssertEqual(restored.cursorPreferences, model.cursorPreferences)
        XCTAssertFalse(restored.webSearchEnabled)
        XCTAssertTrue(restored.wakeWordEnabled)
        XCTAssertEqual(restored.mode, .idle)
        XCTAssertFalse(restored.microphoneReady)
    }

    func testOldChatMessagesDecodeWithoutCitationMetadata() throws {
        let id = UUID()
        let data = try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "role": "assistant",
            "text": "Saved before citations existed.", "timestamp": 0])
        let message = try JSONDecoder().decode(ChatMessage.self, from: data)
        XCTAssertEqual(message.id, id)
        XCTAssertEqual(message.text, "Saved before citations existed.")
        XCTAssertTrue(message.citations.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message)), message)
    }

}
