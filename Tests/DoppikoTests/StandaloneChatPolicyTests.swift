import XCTest
@testable import Doppiko

final class StandaloneChatPolicyTests: XCTestCase {
    func testCompleteGreetingAndConnectionChecksAreIndependentTurns() {
        for request in ["Привет, проверка.", "АЛЛО! Ты меня слышишь?", "Доппико, привет!", "Привет. Как дела?", "Проверка микрофона", "Hello, testing the mic.", "Hi! Can you hear me?", "Спасибо"] {
            XCTAssertTrue(StandaloneChatPolicy.matches(request), request)
        }
    }

    func testGreetingDoesNotSwallowARealTaskOrContinuation() {
        for request in ["Привет, проверь экран", "Привет, открой TradingView", "Проверка экрана", "Привет, продолжай", "Спасибо, верни прежний текст", "Скажи привет", "Hi, open Calculator", "Continue", "", "Алло, что у меня открыто?"] {
            XCTAssertFalse(StandaloneChatPolicy.matches(request), request)
        }
    }
}
