import Foundation
import Speech
import XCTest
@testable import Doppiko

final class WakeWordCapabilityTests: XCTestCase {
    func testRegionVariantUsesSupportedSameLanguageInsteadOfUnrelatedDictationFallback() {
        XCTAssertEqual(WakeWordListener.recognitionLocale("ru-KZ", supported: ["en-US", "ru-RU"]), "ru-RU")
        XCTAssertEqual(WakeWordListener.recognitionLocale("ru_KZ", supported: ["en-US", "ru_RU"]), "ru_RU")
        XCTAssertEqual(WakeWordListener.recognitionLocale("en-KZ", supported: ["en-GB", "en-US", "ru-RU"]), "en-US")
    }

    func testExactLocaleIsPreservedAndUnsupportedLanguageIsNeverChangedToEnglish() {
        XCTAssertEqual(WakeWordListener.recognitionLocale("en_GB", supported: ["en-US", "en-GB"]), "en-GB")
        XCTAssertEqual(WakeWordListener.recognitionLocale("kk-KZ", supported: ["en-US", "ru-RU"]), "kk-KZ")
    }

    func testOnlyTransientInputErrorsPermitBoundedAutomaticRearming() {
        XCTAssertTrue(WakeWordError.audioUnavailable.isRetryable)
        XCTAssertTrue(WakeWordError.audioInterrupted.isRetryable)
        XCTAssertTrue(WakeWordError.audioNoData.isRetryable)
        XCTAssertFalse(WakeWordError.microphonePermission.isRetryable)
        XCTAssertFalse(WakeWordError.recognitionPermission.isRetryable)
        XCTAssertFalse(WakeWordError.localRecognitionUnavailable.isRetryable)
        XCTAssertFalse(WakeWordError.inputLimit.isRetryable)
    }

    func testCapableFirstUseRequestsPermissionAndDenialCannotSelectLegacy() {
        XCTAssertEqual(WakeWordListener.speechAuthorizationPlan(onDeviceSupported: true, status: .notDetermined), .request)
        XCTAssertEqual(WakeWordListener.speechAuthorizationPlan(onDeviceSupported: true, status: .authorized), .onDevice)
        XCTAssertEqual(WakeWordListener.speechAuthorizationPlan(onDeviceSupported: true, status: .denied), .denied)
        XCTAssertEqual(WakeWordListener.speechAuthorizationPlan(onDeviceSupported: true, status: .restricted), .denied)
    }

    func testUnsupportedOnDeviceEngineDoesNotRequestUnnecessarySpeechPermission() {
        for status in [SFSpeechRecognizerAuthorizationStatus.notDetermined, .authorized, .denied, .restricted] {
            XCTAssertEqual(WakeWordListener.speechAuthorizationPlan(onDeviceSupported: false, status: status), .systemCommands)
        }
    }

    func testBenignStartupConfigurationNotificationDoesNotDisableWorkingInput() {
        XCTAssertFalse(WakeWordListener.isInputInterruption(running: true, oldRate: 48_000, oldChannels: 1,
                                                           newRate: 48_000, newChannels: 1))
        XCTAssertTrue(WakeWordListener.isInputInterruption(running: false, oldRate: 48_000, oldChannels: 1,
                                                          newRate: 48_000, newChannels: 1))
        XCTAssertTrue(WakeWordListener.isInputInterruption(running: true, oldRate: 48_000, oldChannels: 1,
                                                          newRate: 44_100, newChannels: 1))
        XCTAssertTrue(WakeWordListener.isInputInterruption(running: true, oldRate: 48_000, oldChannels: 1,
                                                          newRate: .nan, newChannels: 0))
    }

    @MainActor
    func testInactiveListenerNeverClaimsVerifiedWakeOrCreatesAudio() {
        let listener = WakeWordListener()
        XCTAssertEqual(listener.state, .stopped)
        XCTAssertNil(listener.lastFailure)
        XCTAssertNil(listener.diagnosticValues["wakeVerified"])
        XCTAssertEqual(listener.diagnosticValues["activeBackend"] as? String, "none")
        listener.stop()
        XCTAssertNil(listener.diagnosticValues["wakeVerified"])
    }
}
