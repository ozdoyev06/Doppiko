import AppKit
import XCTest
@testable import Doppiko

final class PointingMemoryTests: XCTestCase {
    @MainActor
    func testPagesSurviveReopeningAndDeletingOneConversationLeavesTheOtherIntact() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let thread = UUID(), other = UUID()
        let store = PointingMemory(root: root)
        for i in 1...19 {
            let item = PointingObservation(kind: .hover, time: Date(), displayID: 1, area: .zero, label: "Object " + String(i), jpeg: nil)
            XCTAssertTrue(store.append(item, thread: thread))
            if i == 1 { XCTAssertTrue(store.append(item, thread: other)) }
        }
        let reopened = PointingMemory(root: root)
        XCTAssertEqual(reopened.count(thread), 19)
        XCTAssertEqual(reopened.count(other), 1)
        XCTAssertTrue(try XCTUnwrap(reopened.page(thread: thread, from: 1)).summary.contains("#1 hover · Object 1"))
        XCTAssertTrue(try XCTUnwrap(reopened.page(thread: thread, from: 13)).summary.contains("read_pointing(first: 19)"))
        XCTAssertTrue(try XCTUnwrap(reopened.page(thread: thread, from: 19)).summary.contains("#19 hover · Object 19"))
        XCTAssertNil(reopened.page(thread: thread, from: Int.max))
        reopened.remove(thread)
        XCTAssertEqual(reopened.count(thread), 0)
        XCTAssertEqual(PointingMemory(root: root).count(other), 1)
        reopened.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}
