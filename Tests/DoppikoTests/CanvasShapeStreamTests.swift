import AppKit
import XCTest
@testable import Doppiko

final class CanvasShapeStreamTests: XCTestCase {
    func testCompleteValidatedShapesMayAppearBeforeTheTerminalResponse() throws {
        var stream = ResponseStreamAccumulator()
        var preview: [[CanvasShape]] = []
        func send(_ object: [String: Any]) throws {
            let bytes = try JSONSerialization.data(withJSONObject: object)
            _ = try stream.consume(line: "data: " + String(decoding: bytes, as: UTF8.self))
            _ = try stream.consume(line: "", previewCanvas: { preview.append($0) })
        }
        try send(["type": "response.output_item.added", "output_index": 0, "item": ["type": "function_call", "name": "canvas_action", "id": "art"]])
        let chunks = [#"{"action":"create","title":"{test}","shapes":[{"type":"path","points":[{"x":1,"y":2}"#,
                      ##",{"x":8,"y":9}],"stroke":"#112233"},"##,
                      #"{"type":"text","x":8,"y":10,"text":"} a \"quoted\" [ word"}]}"#]
        for (i, chunk) in chunks.enumerated() {
            let event: [String: Any] = ["type": "response.function_call_arguments.delta", "output_index": 0, "item_id": "art", "delta": chunk]
            try send(event)
            XCTAssertEqual(preview.last?.count ?? 0, i)
        }
        XCTAssertTrue(stream.text.isEmpty)
        XCTAssertTrue(stream.takePublicSpeechUpdates().isEmpty)
        XCTAssertThrowsError(try stream.finish())
    }

    func testAnAddOrAnInvalidShapeCannotBecomeAStreamPreview() {
        for json in [#"{"action":"add","shapes":[{"type":"rect","x":3,"y":4,"width":15,"height":18}]}"#,
                     #"{"action":"create","shapes":[{"type":"ellipse","x":9999,"y":4,"width":15,"height":18}]}"#] {
            var stream = CanvasShapeStream()
            XCTAssertNil(stream.consume(json))
        }
    }

    @MainActor
    func testCancelledPreviewRestoresTheExistingDocumentWithoutAnUndoStep() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let before: [String: Any] = ["type": "ellipse", "x": 20, "y": 30, "width": 55, "height": 42]
        let after = try CanvasShape(["type": "rect", "x": 50, "y": 40, "width": 28, "height": 22])
        let token = UUID()
        workspace.preview([after], for: token)
        XCTAssertFalse(workspace.hasDocument)
        XCTAssertEqual(workspace.shapeCount, 0)
        XCTAssertThrowsError(try workspace.snapshotPNGData())
        workspace.discardPreview(for: token)
        XCTAssertFalse(workspace.isVisible)
        let title = UUID().uuidString
        defer {
            if let window = NSApp.windows.first(where: { $0.title == "Doppiko — " + title }) {
                window.delegate = nil; window.orderOut(nil); window.close()
            }
        }
        _ = try await workspace.perform(["action": "create", "title": title, "shapes": [before]])
        let original = try workspace.snapshotPNGData()
        let revision = workspace.revision
        workspace.preview([after], for: token)
        XCTAssertEqual(try workspace.snapshotPNGData(), original)
        workspace.discardPreview(for: token)
        XCTAssertEqual(try workspace.snapshotPNGData(), original)
        XCTAssertEqual(workspace.revision, revision)
    }
}
