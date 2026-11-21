import AppKit
import XCTest
@testable import Doppiko

final class ScreenRegionClipboardTests: XCTestCase {
    @MainActor
    func testSelectedPixelsCanBePastedAsAnImageAndInvalidRectanglesPreservePreviousContents() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 20, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 80, bitsPerPixel: 32))
        let data = try XCTUnwrap(bitmap.bitmapData)
        for y in 0..<16 {
            for x in 0..<20 {
                let at = y * bitmap.bytesPerRow + x * 4
                data[at] = x < 10 ? 240 : 5
                data[at + 1] = y < 8 ? 230 : 12
                data[at + 2] = 12; data[at + 3] = 255
            }
        }
        let snapshot = DesktopSnapshot(jpegData: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
            width: 20, height: 16, displayBounds: CGRect(x: -800, y: 0, width: 800, height: 640),
            displayID: 2, cursor: .zero, trail: [], capturedAt: Date())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let region = ["x": 13, "y": 1, "width": 5, "height": 4]
        let receipt = try snapshot.copyImageRegion(region, to: board)
        XCTAssertTrue(receipt.contains("5×4"))
        let png = try XCTUnwrap(board.data(forType: .png))
        let crop = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(crop.pixelsWide, 5)
        XCTAssertEqual(crop.pixelsHigh, 4)
        let firstPixel = try XCTUnwrap(crop.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(firstPixel.redComponent, 0.15)
        XCTAssertGreaterThan(firstPixel.greenComponent, 0.75)
        XCTAssertTrue(board.canReadObject(forClasses: [NSImage.self], options: nil))
        XCTAssertNotNil(board.data(forType: .tiff))
        let revision = board.changeCount
        for invalid: [String: Any] in [[:], ["x": true, "y": 0, "width": 1, "height": 2],
            ["x": 18, "y": 2, "width": 10, "height": 5], ["x": 0, "y": 2, "width": 0, "height": 3]] {
            XCTAssertThrowsError(try snapshot.copyImageRegion(invalid, to: board))
        }
        XCTAssertEqual(board.changeCount, revision)
        XCTAssertEqual(board.data(forType: .png), png)
    }
}
