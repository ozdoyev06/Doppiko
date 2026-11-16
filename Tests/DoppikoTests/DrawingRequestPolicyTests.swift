import XCTest
@testable import Doppiko

final class DrawingRequestPolicyTests: XCTestCase {
    func testExactReportedRequestPlacesArtworkOnTheDesktop() {
        XCTAssertTrue(DrawingRequestPolicy.usesScreenOverlay(
            "Худопика, короче, я хочу, чтобы ты нарисовал на рабочем столе императора."))
    }

    func testExplicitOverlayPlacementIsNotCancelledByArtworkWords() {
        for request in [
            "Нарисуй портрет прямо на экране.",
            "На рабочем столе нарисуй императора.",
            "Нарисуй пейзаж поверх обоев.",
            "Обведи красным кругом кнопку прямо на экране.",
            "Draw an illustration directly on the desktop.",
            "Paint a portrait directly over my desktop wallpaper.",
            "Mark the button on the screen with an arrow.",
            "Sketch the emperor on-screen."
        ] {
            XCTAssertTrue(DrawingRequestPolicy.usesScreenOverlay(request), request)
        }
    }

    func testWhitespaceCaseAndYoAreNormalized() {
        XCTAssertTrue(DrawingRequestPolicy.usesScreenOverlay(" НАРИСУЙ\nпортрет\tНА   МОЁМ ЭКРАНЕ. "))
        XCTAssertTrue(DrawingRequestPolicy.usesScreenOverlay("DRAW\t a portrait\nON  MY DESKTOP"))
    }

    func testVisibleReferencesAreNotDrawingDestinations() {
        for request in [
            "Нарисуй императора по образцу на экране.",
            "Нарисуй портрет по картинке на рабочем столе.",
            "Нарисуй императора, который сейчас на экране.",
            "Draw the emperor shown on the screen.",
            "Sketch a portrait based on the photo on my desktop.",
            "Draw a portrait like the one on screen."
        ] {
            XCTAssertFalse(DrawingRequestPolicy.usesScreenOverlay(request), request)
        }
        XCTAssertTrue(DrawingRequestPolicy.usesScreenOverlay(
            "По образцу на экране нарисуй императора на рабочем столе."))
        XCTAssertTrue(DrawingRequestPolicy.usesScreenOverlay(
            "Draw a portrait on the desktop using the reference on the screen."))
    }

    func testDepictedScreensAndDesktopComputersAreNotTheMacOverlay() {
        for request in [
            "Нарисуй экран телефона.",
            "Нарисуй телефон: на его экране должен быть император.",
            "Нарисуй портрет на экране телефона.",
            "Draw a desktop computer.",
            "Draw a desktop computer showing the emperor on its screen.",
            "Draw a portrait on the screen of a phone."
        ] {
            XCTAssertFalse(DrawingRequestPolicy.usesScreenOverlay(request), request)
        }
    }

    func testSeparateCanvasWindowAndImageFilesTakePrecedence() {
        for request in [
            "Нарисуй императора на экране в отдельном окне.",
            "Нарисуй на отдельном холсте императора по образцу на экране.",
            "Нарисуй императора отдельной картинкой, не поверх обоев.",
            "Нарисуй императора на рабочем столе как картинку файл.",
            "Нарисуй императора и сохрани рисунок на рабочем столе.",
            "Нарисуй императора по образцу на экране и сохрани на рабочем столе.",
            "Нарисуй императора в PNG на рабочем столе.",
            "Нарисуй императора в файл на рабочем столе.",
            "Draw an emperor on a new canvas and save the PNG on Desktop.",
            "Draw a portrait in a separate window on the screen.",
            "Draw an image file on the desktop.",
            "Draw a portrait as a PNG on the desktop.",
            "Draw a portrait as a file on the desktop.",
            "Draw a portrait and save it to Desktop."
        ] {
            XCTAssertFalse(DrawingRequestPolicy.usesScreenOverlay(request), request)
        }
    }

    func testNegatedPlacementAndUnrelatedDesktopMentionsDoNotOptIn() {
        for request in [
            "Не рисуй на экране.",
            "Нарисуй портрет, но не на рабочем столе.",
            "Do not draw on the desktop.",
            "Draw a portrait, not on the screen.",
            "Что сейчас на рабочем столе?",
            "Нарисуй императора.",
            "Desktop computer",
            ""
        ] {
            XCTAssertFalse(DrawingRequestPolicy.usesScreenOverlay(request), request)
        }
        XCTAssertTrue(DrawingRequestPolicy.usesScreenOverlay(
            "Нарисуй не в отдельном окне, а на экране."))
    }
}
