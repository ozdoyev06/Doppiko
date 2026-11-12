import XCTest
@testable import Doppiko

final class FileAgentIntentTests: XCTestCase {
    func testExplicitCleanupPrefetchesItsSourceWithoutNeedingScreen() {
        XCTAssertTrue(FileAgentIntent.isDirectFileTask("Доппико, убери файлы с рабочего стола в папку Archive"))
        XCTAssertEqual(FileAgentIntent.prefetchLocation("Move the files from Downloads to Desktop"), .downloads)
        XCTAssertEqual(FileAgentIntent.prefetchLocation("Перенеси файлы с рабочего стола в папку Archive"), .desktop)
    }
    func testQuestionsAndNegationNeverPrefetchPrivateFolders() {
        for text in ["Как переместить файлы с рабочего стола?", "Why move files from Desktop?", "Не перемещай файлы с рабочего стола", "Create a folder on Desktop"] {
            XCTAssertNil(FileAgentIntent.prefetchLocation(text))
        }
        XCTAssertNil(FileAgentIntent.prefetchLocation("Убери документы в папку Archive"), "A generic noun must not expose the Documents directory")
    }
    func testPointedFilesRetainTheirImageAndAmbiguousRootsWaitForModel() {
        XCTAssertFalse(FileAgentIntent.isDirectFileTask("Перемести вот эту папку на рабочий стол"))
        XCTAssertFalse(FileAgentIntent.isDirectFileTask("Move selected files on screen into a folder"))
        XCTAssertNil(FileAgentIntent.prefetchLocation("Move files between Desktop and Downloads"))
        XCTAssertFalse(FileAgentIntent.isDirectFileTask("Обведи здание на обоях"))
    }
}
