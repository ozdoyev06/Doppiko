import XCTest
@testable import Doppiko

final class APIRateLimitTests: XCTestCase {
    func testVeryLongProviderDelayCannotOverflowErrorDisplay() {
        let until = Date(timeIntervalSince1970: 1e20)
        XCTAssertNotNil(OpenAIError.cooldown(until).errorDescription)
    }

    @MainActor
    func testTranscriptionCooldownStopsRecordingButDoesNotBlockTextModel() async throws {
        let suite = "DoppikoRateLimitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = APIRateLimitGate(defaults: defaults)
        gate.record(model: OpenAIClient.transcriptionModel, delay: 120)
        let model = AppModel(persistenceEnabled: false, userDefaults: defaults, networkEnabled: true)
        model.startListening(showConversation: false)
        XCTAssertEqual(model.mode, .idle)
        XCTAssertNil(model.apiCooldownUntil)
        XCTAssertNotNil(model.lastError)
        XCTAssertFalse(model.isConversationVisible, "A background voice cooldown must not reopen the popup")
        var keyAccessed = false
        let client = OpenAIClient(rateLimitGate: gate, keyProvider: { keyAccessed = true; return nil })
        do {
            _ = try await client.respond(input: [["role": "user", "content": "Hello"]])
            XCTFail("The test supplies no key")
        } catch let error as OpenAIError {
            switch error {
            // The production Keychain may contain an inaccessible key even
            // though this test's injected provider deliberately returns nil.
            case .missingKey, .keychain: break
            default: XCTFail("Text was blocked by the unrelated audio deadline: \(error)")
            }
        } catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertTrue(keyAccessed)
    }

    @MainActor
    func testProviderDeadlineSurvivesRelaunchAndExpiresWithoutRequest() async throws {
        let suite = "DoppikoRateLimitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        APIRateLimitGate(defaults: defaults).record(model: OpenAIClient.model, delay: 1728, now: now)
        let restored = APIRateLimitGate(defaults: defaults)
        XCTAssertThrowsError(try restored.check(model: OpenAIClient.model, now: now.addingTimeInterval(1727)))
        XCTAssertNoThrow(try restored.check(model: OpenAIClient.model, now: now.addingTimeInterval(1728)))
        XCTAssertNoThrow(try restored.check(model: OpenAIClient.transcriptionModel, now: now))
    }

    @MainActor
    func testCooldownRejectsBeforeKeyAccessOrBudgetReservation() async throws {
        let suite = "DoppikoRateLimitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = APIRateLimitGate(defaults: defaults)
        gate.record(model: OpenAIClient.model, delay: 120)
        let ledger = BudgetLedger(defaults: defaults)
        var keyAccessed = false
        let client = OpenAIClient(ledger: ledger, rateLimitGate: gate, keyProvider: { keyAccessed = true; return nil })
        do {
            _ = try await client.respond(input: [["role": "user", "content": "2+2"]])
            XCTFail("A provider deadline must stop the call locally")
        } catch OpenAIError.cooldown { } catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(keyAccessed)
        XCTAssertEqual(ledger.estimatedSpent, 0)
    }

    @MainActor
    func testVoiceAndTextStayLocalDuringTerraCooldown() async throws {
        let suite = "DoppikoRateLimitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        APIRateLimitGate(defaults: defaults).record(model: OpenAIClient.model, delay: 120)
        let model = AppModel(persistenceEnabled: false, userDefaults: defaults, networkEnabled: true)
        model.draft = "Сохрани этот черновик"
        model.send()
        XCTAssertEqual(model.mode, .idle)
        XCTAssertEqual(model.messages.count, 1)
        XCTAssertEqual(model.draft, "Сохрани этот черновик")
        XCTAssertNotNil(model.lastError)
        model.startListening()
        XCTAssertEqual(model.mode, .idle)
        XCTAssertNotNil(model.apiCooldownUntil)
    }
}
