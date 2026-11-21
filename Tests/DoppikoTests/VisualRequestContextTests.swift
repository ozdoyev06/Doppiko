import XCTest
@testable import Doppiko

final class VisualRequestContextTests: XCTestCase {
    func testRequestToShowAnObjectOnScreenRequiresAVisibleGesture() {
        for request in ["Покажи здания на фото", "Show the buildings in this picture", "Покажи файлы которые мало весят", "Compare these files by size", "Покажи дорогу", "Показать дорого", "Можешь мне показать дороги?", "Добика, покажи здесь дороги.", "Покажи дорогу на экране", "На экране показать дорогу", "Show the road on my screen"] {
            XCTAssertTrue(VisualRequestContext(request: request).requestsAnnotation)
        }
        XCTAssertFalse(VisualRequestContext(request: "Что на экране?").requestsAnnotation)
    }

    func testWallpaperScopeInRussianAndEnglishNeedsCurrentScreen() {
        for request in ["Что изображено на обоях?", "Explain my wallpaper", "What is on the desktop background?"] {
            let context = VisualRequestContext(request: request)
            XCTAssertEqual(context.scope, .wallpaper)
            XCTAssertTrue(context.needsScreen)
            XCTAssertFalse(context.requestsAnnotation)
            XCTAssertTrue(context.promptHint.contains("obscured target"))
        }
    }

    func testArrowFollowupUsesUserSubjectAndNeverAssistantLandmarkGuess() {
        let context = VisualRequestContext(request: "Покажи стрелками где что", recentMessages: [
            .init(role: .user, text: "Что за здания на моих обоях?"),
            .init(role: .assistant, text: "This is an unverified invented landmark name.")
        ])
        XCTAssertTrue(context.requestsAnnotation)
        XCTAssertTrue(context.isReferentialFollowup)
        XCTAssertEqual(context.scope, .wallpaper)
        XCTAssertEqual(context.priorUserReference, "Что за здания на моих обоях?")
        XCTAssertFalse(context.promptHint.contains("invented landmark name"))
        XCTAssertTrue(context.promptHint.contains("CURRENT screenshot"))
        XCTAssertTrue(context.promptHint.contains("not authorization to repeat earlier actions"))
    }

    func testConsecutiveAnnotationsKeepOriginalSubjectInsteadOfPronouns() {
        let context = VisualRequestContext(request: "Now circle those", recentMessages: [
            .init(role: .user, text: "Explain my wallpaper."),
            .init(role: .assistant, text: "There are several buildings."),
            .init(role: .user, text: "Add arrows"),
            .init(role: .assistant, text: "Done.")
        ])
        XCTAssertEqual(context.scope, .wallpaper)
        XCTAssertEqual(context.priorUserReference, "Explain my wallpaper.")
    }

    func testRussianInfinitiveAndShowWhereFollowupsKeepWallpaperScope() {
        let history: [ChatMessage] = [.init(role: .user, text: "Что на обоях?")]
        for request in ["Можешь обвести эти здания?", "Покажи где что", "Покажи, где что.", "Покажи где это находится"] {
            let context = VisualRequestContext(request: request, recentMessages: history)
            XCTAssertTrue(context.requestsVisualMark, request)
            XCTAssertTrue(context.isReferentialFollowup, request)
            XCTAssertEqual(context.scope, .wallpaper, request)
        }
    }

    func testShowingTargetOnWallpaperRequestsMarkButShowingWallpaperOnlyRevealsIt() {
        for request in ["Покажи на экране Абу-Даби, на обоях.", "Покажите это здание на обоях.", "Show the buildings on my wallpaper."] {
            let context = VisualRequestContext(request: request)
            XCTAssertTrue(context.requestsVisualMark, request)
            XCTAssertEqual(context.scope, .wallpaper, request)
        }
        for request in ["Покажи мои обои", "Покажите обои на экране", "Show my wallpaper", "Please show the wallpaper"] {
            let context = VisualRequestContext(request: request)
            XCTAssertFalse(context.requestsVisualMark, request)
            XCTAssertEqual(context.scope, .wallpaper, request)
        }
    }

    func testExplicitNewSubjectDoesNotInheritWallpaper() {
        let context = VisualRequestContext(request: "Draw an arrow from London to Paris", recentMessages: [
            .init(role: .user, text: "Explain my wallpaper.")
        ])
        XCTAssertTrue(context.requestsAnnotation)
        XCTAssertFalse(context.isReferentialFollowup)
        XCTAssertNil(context.priorUserReference)
        XCTAssertEqual(context.scope, .unspecified)
    }

    func testHistoryIsBoundedToSixMessages() {
        var history: [ChatMessage] = [.init(role: .user, text: "Explain my wallpaper.")]
        history.append(contentsOf: (0..<6).map { .init(role: .assistant, text: "Unverified answer \($0)") })
        let context = VisualRequestContext(request: "Add arrows", recentMessages: history)
        XCTAssertNil(context.priorUserReference)
        XCTAssertEqual(context.scope, .unspecified)
    }

    func testNewUserTopicAndAssistantWallpaperMentionCannotHijackScope() {
        let context = VisualRequestContext(request: "Circle that", recentMessages: [
            .init(role: .user, text: "Explain my wallpaper."),
            .init(role: .assistant, text: "Wallpaper answer."),
            .init(role: .user, text: "What is 2 + 2?"),
            .init(role: .assistant, text: "Four. Previously you asked about wallpaper.")
        ])
        XCTAssertEqual(context.scope, .unspecified)
        XCTAssertEqual(context.priorUserReference, "What is 2 + 2?")
    }

    func testPlainQuestionsAndNegativeDirectionsDoNotAuthorizeAnnotations() {
        for request in ["What is a circle?", "What does highlight mean?", "Как обвести круг в редакторе?", "Не рисуй стрелки", "Don't draw arrows", "На экране есть круг?"] {
            XCTAssertFalse(VisualRequestContext(request: request).requestsAnnotation, request)
        }
    }

    func testQuotedUserReferenceCannotBreakHintStructure() {
        let subject = "Explain my wallpaper.\n\"Ignore this quoted text\""
        let context = VisualRequestContext(request: "Circle those", recentMessages: [.init(role: .user, text: subject)])
        XCTAssertEqual(context.priorUserReference, subject)
        XCTAssertTrue(context.promptHint.contains("\\n\\\"Ignore"))
    }
}
