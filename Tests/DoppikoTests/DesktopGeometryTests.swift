import XCTest
@testable import Doppiko

final class DesktopGeometryTests: XCTestCase {
    private func snapshot(bounds: CGRect = CGRect(x: -1440, y: -900, width: 1440, height: 900)) -> DesktopSnapshot {
        DesktopSnapshot(jpegData: Data(), width: 1280, height: 800, displayBounds: bounds, displayID: 1,
                        cursor: CGPoint(x: 640, y: 400), trail: [], capturedAt: Date(timeIntervalSince1970: 0))
    }

    func testMapsImageCoordinatesToNegativeOriginDisplay() throws {
        // A display above and left of the main monitor still uses Quartz's
        // top-left global coordinate system. Scaling must not use Retina pixels.
        let point = try snapshot().globalPoint(x: 640, y: 400)
        XCTAssertEqual(point.x, -720, accuracy: 0.0001)
        XCTAssertEqual(point.y, -450, accuracy: 0.0001)
    }

    func testRetinaCaptureMapsToLogicalDisplayPoints() throws {
        let image = snapshot(bounds: CGRect(x: 1440, y: 0, width: 2560, height: 1600))
        let point = try image.globalPoint(x: 320, y: 200)
        XCTAssertEqual(point.x, 2080, accuracy: 0.0001)
        XCTAssertEqual(point.y, 400, accuracy: 0.0001)
    }

    func testRejectsOutOfImageAndNonFiniteCoordinates() {
        for point in [CGPoint(x: -1, y: 0), CGPoint(x: 1280, y: 0), CGPoint(x: 0, y: 800),
                      CGPoint(x: CGFloat.infinity, y: 1), CGPoint(x: CGFloat.nan, y: 1)] {
            XCTAssertThrowsError(try snapshot().globalPoint(x: point.x, y: point.y))
        }
    }
}
