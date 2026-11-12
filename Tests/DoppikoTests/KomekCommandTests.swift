import XCTest
@testable import Doppiko

final class KomekCommandTests: XCTestCase {
    func testExactLocalLaunchPhrasesDoNotHijackQuestions() {
        for text in ["Открой Комек АИ", "Komek.AI", "запусти көмек", "Launch Komek AI", "  комек аи! "] {
            XCTAssertTrue(KomekCommand.matches(text),text)
        }
        for text in ["Что такое Komek AI?", "Как запустить Комек АИ?", "Не открывай Komek", "Open Komek and send a message"] {
            XCTAssertFalse(KomekCommand.matches(text),text)
        }
    }
    @MainActor func testOpeningTheOptionalModuleNeedsNoAIKeyOrNetwork() {
        let model = AppModel(persistenceEnabled:false,networkEnabled:false)
        var opened = 0
        model.openKomekAddon = { opened += 1; return "Opening optional module" }
        model.send("Открой Комек АИ")
        XCTAssertEqual(opened,1)
        XCTAssertEqual(model.mode,.idle)
        XCTAssertNil(model.lastError)
        XCTAssertEqual(model.messages.last?.text,"Opening optional module")
    }
}
