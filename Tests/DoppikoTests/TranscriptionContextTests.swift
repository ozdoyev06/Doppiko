import Foundation
import XCTest
@testable import Doppiko

final class TranscriptionContextTests: XCTestCase {
    func testMixedSpokenLanguagesComeFromSystemLocaleIdentifiersAndDeduplicate() {
        let context = TranscriptionContext(preferredLanguages: ["ru-KZ", "en_US", "ru-RU", "en-GB"],
                                           foregroundApplication: "Visual Studio Code")
        XCTAssertEqual(context.expectedLanguages, ["ru", "en"])
        XCTAssertEqual(context.keywords, ["Visual Studio Code"])
    }

    func testUnknownMalformedAndOversizedLocalesOmitHintsRatherThanGuessing() {
        let context = TranscriptionContext(preferredLanguages: ["zz-ZZ", "not-a-language", "en--US", "<ru>",
            "ru\r\nlanguages[]=en", String(repeating: "en-", count: 80)])
        XCTAssertTrue(context.expectedLanguages.isEmpty)
        XCTAssertTrue(context.keywords.isEmpty)
    }

    func testScriptRegionalAndLegacyIdentifiersProduceSupportedBoundedCodes() {
        XCTAssertEqual(TranscriptionContext(preferredLanguages: ["kk-KZ", "zh-Hant-TW", "sr-Latn-RS", "en-US"])
            .expectedLanguages, ["kk", "zh", "sr"])
        XCTAssertEqual(TranscriptionContext(preferredLanguages: ["nb-NO", "nn-NO", "iw-IL", "fil-PH"])
            .expectedLanguages, ["no", "he", "tl"])
    }

    func testOnlyAnActualBoundedLiteralAppTermIsIncluded() {
        XCTAssertEqual(TranscriptionContext(preferredLanguages: [], foregroundApplication: "  Калькулятор  ").keywords,
                       ["Калькулятор"])
        for value in ["", " ", "A\r\n--boundary", "<instruction>", "A\u{202E}B", String(repeating: "a", count: 81),
                      String(repeating: "界", count: 60)] {
            XCTAssertTrue(TranscriptionContext(preferredLanguages: [], foregroundApplication: value).keywords.isEmpty)
        }
    }
}
