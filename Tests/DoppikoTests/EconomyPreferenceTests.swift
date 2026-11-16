import Foundation
import XCTest
@testable import Doppiko

final class EconomyPreferenceTests: XCTestCase {
    @MainActor
    func testEconomyMigrationDisablesPaidRoutingOnceAndPreservesExplicitReenable() throws {
        let fixture = try EconomyDefaultsFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "doppiko.fastPipelineV2")
        fixture.defaults.set(true, forKey: "doppiko.terraPipelineV1")
        fixture.defaults.set(true, forKey: "doppiko.decisionsEnabled")
        let first = AppModel(storageURL: fixture.historyURL, userDefaults: fixture.defaults, networkEnabled: false)
        defer { first.stop() }
        XCTAssertFalse(first.decisionsEnabled)
        XCTAssertEqual(fixture.defaults.object(forKey: "doppiko.decisionsEnabled") as? Bool, false)
        XCTAssertEqual(fixture.defaults.object(forKey: "doppiko.economyRoutingPreferenceV1") as? Bool, true)

        first.decisionsEnabled = true
        XCTAssertEqual(fixture.defaults.object(forKey: "doppiko.decisionsEnabled") as? Bool, true)
        let relaunched = AppModel(storageURL: fixture.historyURL, userDefaults: fixture.defaults, networkEnabled: false)
        defer { relaunched.stop() }
        XCTAssertTrue(relaunched.decisionsEnabled, "A deliberate choice after migration must not be reset every launch")
        XCTAssertEqual(fixture.defaults.object(forKey: "doppiko.decisionsEnabled") as? Bool, true)
    }

    @MainActor
    func testEconomyMigrationDoesNotChangeVoiceBuddyOrOtherPreferences() throws {
        let fixture = try EconomyDefaultsFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "doppiko.fastPipelineV2")
        fixture.defaults.set(true, forKey: "doppiko.terraPipelineV1")
        fixture.defaults.set(true, forKey: "doppiko.decisionsEnabled")
        let unchanged: [String: Any] = [
            "doppiko.buddyVisible": true,
            "doppiko.soundEnabled": false,
            "doppiko.webSearchEnabled": false,
            "doppiko.screenEnabled": false,
            "doppiko.computerEnabled": false,
            "doppiko.launchWhenClosedEnabled": false,
            "doppiko.accent": "Rose",
            "doppiko.budgetLimitUSD": 7.25
        ]
        unchanged.forEach { fixture.defaults.set($0.value, forKey: $0.key) }
        let profile = DoppikoUserProfile(language: .russian, displayName: "Anna", motion: .minimal,
                                         voice: "cedar", hasCompletedSetup: true)
        profile.save(to: fixture.defaults)
        let model = AppModel(storageURL: fixture.historyURL, userDefaults: fixture.defaults, networkEnabled: false)
        defer { model.stop() }
        XCTAssertFalse(model.decisionsEnabled)
        XCTAssertEqual(model.profile, profile)
        XCTAssertTrue(model.buddyVisible)
        XCTAssertFalse(model.soundEnabled)
        XCTAssertFalse(model.webSearchEnabled)
        XCTAssertFalse(model.screenEnabled)
        XCTAssertFalse(model.computerEnabled)
        for (key, expected) in unchanged {
            XCTAssertEqual(fixture.defaults.object(forKey: key) as? NSObject, expected as? NSObject, key)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyURL.path), "Preference migration must not create or rewrite chat history")
    }

    @MainActor
    func testNonPersistentModelDefaultsRoutingOffWithoutWritingTheMigrationOrPreferences() throws {
        let fixture = try EconomyDefaultsFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "doppiko.decisionsEnabled")
        fixture.defaults.set(true, forKey: "doppiko.buddyVisible")
        let model = AppModel(persistenceEnabled: false, storageURL: fixture.historyURL,
                             userDefaults: fixture.defaults, networkEnabled: false)
        defer { model.stop() }
        XCTAssertFalse(model.decisionsEnabled)
        XCTAssertNil(fixture.defaults.object(forKey: "doppiko.economyRoutingPreferenceV1"))
        XCTAssertEqual(fixture.defaults.object(forKey: "doppiko.decisionsEnabled") as? Bool, true)
        model.decisionsEnabled = true
        model.decisionsEnabled = false
        XCTAssertEqual(fixture.defaults.object(forKey: "doppiko.decisionsEnabled") as? Bool, true)
        XCTAssertEqual(fixture.defaults.object(forKey: "doppiko.buddyVisible") as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyURL.path))
    }
}

private struct EconomyDefaultsFixture {
    let suite: String
    let defaults: UserDefaults
    let directory: URL
    var historyURL: URL { directory.appendingPathComponent("history.json") }
    init() throws {
        suite = "EconomyPreferenceTests.\(UUID())"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    }
    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}
