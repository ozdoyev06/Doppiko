import CoreGraphics
import XCTest
@testable import Doppiko

final class CompanionGeometryTests: XCTestCase {
    func testAllStatesKeepOneCenterAndTopAnchorOnANormalDisplay() {
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let visible = CGRect(x: 0, y: 0, width: 1600, height: 976)
        let states: [(Bool, Bool, CGSize)] = [
            (false, false, CGSize(width: 124, height: 24)),
            (false, true, CGSize(width: 224, height: 44)),
            (true, false, CGSize(width: 440, height: 350))
        ]
        for (expanded, busy, size) in states {
            let frame = CompanionGeometry.frame(screenFrame: screen, visibleFrame: visible,
                                                 safeAreaTop: 0, expanded: expanded, busy: busy)
            XCTAssertEqual(frame.size, size)
            XCTAssertEqual(frame.midX, screen.midX)
            XCTAssertEqual(frame.maxY, 998)
        }
    }

    func testNotchedDisplayPlacesEveryStateBelowTheProtectedCameraArea() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 944)
        for (expanded, busy) in [(false, false), (false, true), (true, true)] {
            let frame = CompanionGeometry.frame(screenFrame: screen, visibleFrame: visible,
                                                 safeAreaTop: 38, expanded: expanded, busy: busy)
            XCTAssertEqual(frame.midX, 756)
            XCTAssertEqual(frame.maxY, 941)
            XCTAssertLessThan(frame.maxY, screen.maxY - 38)
        }
    }

    func testExternalDisplayWithNegativeOriginUsesItsOwnGlobalCoordinates() {
        let screen = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        let visible = CGRect(x: -1920, y: -200, width: 1920, height: 1056)
        let frame = CompanionGeometry.frame(screenFrame: screen, visibleFrame: visible,
                                             safeAreaTop: 0, expanded: true, busy: false)
        XCTAssertEqual(frame.midX, -960)
        XCTAssertEqual(frame.maxY, 878)
        XCTAssertEqual(frame.size, CGSize(width: 440, height: 350))
        XCTAssertTrue(screen.contains(frame))
    }

    func testExternalMenuBarVisibilityDoesNotMoveTheAnchor() {
        let screen = CGRect(x: 1440, y: 80, width: 1280, height: 800)
        let full = CompanionGeometry.frame(screenFrame: screen, visibleFrame: screen,
                                            safeAreaTop: 0, expanded: true, busy: false)
        let withMenu = CompanionGeometry.frame(screenFrame: screen,
                                               visibleFrame: CGRect(x: 1440, y: 80, width: 1280, height: 776),
                                               safeAreaTop: 0, expanded: true, busy: false)
        XCTAssertEqual(full, withMenu)
        XCTAssertEqual(full.maxY, 878)
    }

    func testSmallScreensClampThePanelWithoutChangingItsTopAnchor() {
        let screen = CGRect(x: 40, y: -70, width: 180, height: 140)
        let visible = CGRect(x: 40, y: -70, width: 180, height: 116)
        for (expanded, busy) in [(false, false), (false, true), (true, false)] {
            let frame = CompanionGeometry.frame(screenFrame: screen, visibleFrame: visible,
                                                 safeAreaTop: 0, expanded: expanded, busy: busy)
            XCTAssertEqual(frame.maxY, screen.maxY - 2)
            XCTAssertEqual(frame.midX, screen.midX)
            XCTAssertLessThanOrEqual(frame.width, screen.width - 24)
            XCTAssertLessThanOrEqual(frame.height, visible.height - 24)
            XCTAssertTrue(screen.contains(frame))
        }
        let underLargeInset = CompanionGeometry.frame(screenFrame: screen, visibleFrame: visible,
                                                       safeAreaTop: 110, expanded: true, busy: false)
        XCTAssertGreaterThanOrEqual(underLargeInset.minY, screen.minY + 12)
        XCTAssertEqual(underLargeInset.maxY, screen.maxY - 113)
    }

    func testExpandedStateTakesPriorityOverBusyAndMissingVisibleFrameFallsBack() {
        let screen = CGRect(x: 120, y: 40, width: 1000, height: 700)
        let frame = CompanionGeometry.frame(screenFrame: screen, visibleFrame: .zero,
                                             safeAreaTop: 0, expanded: true, busy: true)
        XCTAssertEqual(frame.size, CGSize(width: 440, height: 350))
        XCTAssertEqual(frame.midX, screen.midX)
        XCTAssertEqual(frame.maxY, screen.maxY - 2)
    }
}
