import XCTest
@testable import Doppiko

final class CanvasShapeTests: XCTestCase {
    private func rectangle(_ changes: [String: Any] = [:]) -> [String: Any] {
        var shape: [String: Any] = ["type": "rect", "x": 10, "y": 20,
                                  "width": 120, "height": 80, "fill": "#F3A65C"]
        for (key, value) in changes { shape[key] = value }
        return shape
    }

    func testBoundsAndFiniteNumbersAreRequired() throws {
        let valid = try CanvasShape(rectangle())
        XCTAssertEqual(valid.kind, .rect)
        XCTAssertEqual(valid.fill?.hex, "#F3A65C")
        let changes: [[String: Any]] = [["x": -1], ["x": 950], ["height": 0],
                                       ["width": Double.infinity], ["y": Double.nan], ["x": true]]
        for change in changes {
            XCTAssertThrowsError(try CanvasShape(rectangle(change)))
        }
    }

    func testOnlySmallHexPaintAndStrokeWidthsAreAccepted() throws {
        XCTAssertThrowsError(try CanvasShape(rectangle(["fill": "url(https://example.com/a.svg)"])))
        XCTAssertThrowsError(try CanvasShape(rectangle(["fill": "red"])))
        XCTAssertThrowsError(try CanvasShape(rectangle(["strokeWidth": 13])))
        XCTAssertThrowsError(try CanvasShape(rectangle(["strokeWidth": true])))
        XCTAssertThrowsError(try CanvasShape(rectangle(["fill": "none", "stroke": "none"])))
        let lineWidth = try CanvasShape(rectangle(["lineWidth": 7]))
        XCTAssertEqual(lineWidth.strokeWidth, 7)
    }

    func testPathSupportsObjectAndPairPointsButRemainsBounded() throws {
        let objects: [String: Any] = ["type": "path", "points": [["x": 50, "y": 70], ["x": 90, "y": 110]], "closed": true]
        let pairs: [String: Any] = ["type": "path", "points": [[50, 70], [90, 110]], "closed": true]
        XCTAssertEqual(try CanvasShape(objects), try CanvasShape(pairs))
        XCTAssertThrowsError(try CanvasShape(["type": "path", "points": [[0, 0], [1001, 10]]]))
        XCTAssertThrowsError(try CanvasShape(["type": "path", "points": Array(repeating: [0, 0], count: 97)]))
        XCTAssertThrowsError(try CanvasShape(["type": "path", "points": [[0, 0], [10, 10]], "closed": 1]))
    }

    func testTextIsPrintableAndSizedForTheCanvas() throws {
        let text = try CanvasShape(["type": "text", "x": 60, "y": 40, "text": "Hello\nSunshine", "fontSize": 32])
        XCTAssertEqual(text.fill?.hex, "#161616")
        XCTAssertThrowsError(try CanvasShape(["type": "text", "x": 0, "y": 0, "text": "Hello\u{0000}"]))
        XCTAssertThrowsError(try CanvasShape(["type": "text", "x": 0, "y": 680, "text": "Hello", "fontSize": 48]))
        XCTAssertThrowsError(try CanvasShape(["type": "text", "x": 0, "y": 0, "text": String(repeating: "a", count: 241)]))
    }

    func testBatchRejectsOversizedOrPartiallyInvalidInput() throws {
        XCTAssertEqual(try CanvasShape.parseBatch([rectangle(), rectangle()]).count, 2)
        XCTAssertThrowsError(try CanvasShape.parseBatch(Array(repeating: rectangle(), count: 49)))
        XCTAssertThrowsError(try CanvasShape.parseBatch([rectangle(), rectangle(["x": -10])]))
        XCTAssertThrowsError(try CanvasShape.parseBatch([]))
    }

    func testUndoPreservesPriorUnsavedDrawingAcrossCreateAndClear() throws {
        let original = try CanvasShape(rectangle())
        let next = try CanvasShape(rectangle(["fill": "#72BAA6"]))
        var document = CanvasDocument()
        try document.add([original])
        try document.replace(with: [next])
        XCTAssertEqual(document.shapes, [next])
        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.shapes, [original])
        document.clear()
        XCTAssertTrue(document.shapes.isEmpty)
        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.shapes, [original])
    }

    func testDocumentLimitDoesNotMutateTheExistingDrawing() throws {
        let shape = try CanvasShape(rectangle())
        var document = CanvasDocument()
        for _ in 0..<16 { try document.add(Array(repeating: shape, count: 48)) }
        XCTAssertEqual(document.shapes.count, 768)
        XCTAssertThrowsError(try document.add([shape]))
        XCTAssertEqual(document.shapes.count, 768)
    }
}
