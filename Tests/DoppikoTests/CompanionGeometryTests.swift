import CoreGraphics
import XCTest
@testable import Doppiko

final class CompanionGeometryTests: XCTestCase {
    func testLiquidRevealPreservesTheAnchorAtEveryNativeFrame() {
        let small = CGRect(x: 738, y: 976, width: 124, height: 24)
        let large = CGRect(x: 580, y: 650, width: 440, height: 350)
        var previousHeight: CGFloat = 0
        for step in 0...60 {
            let progress = CompanionGeometry.liquidEase(CGFloat(step) / 60)
            let frame = CompanionGeometry.interpolate(small, large, progress: progress)
            XCTAssertEqual(frame.midX, 800, accuracy: 0.001)
            XCTAssertEqual(frame.maxY, 1000, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(frame.height, previousHeight)
            previousHeight = frame.height
        }
    }

    func testLiquidSurfaceHasARealNarrowNeckBeforeItsShouldersRelease() {
        let intermediate = CGRect(x: 0, y: 0, width: 282, height: 187)
        let drop = CompanionGeometry.liquidMetrics(in: intermediate, reveal: 0.5, activity: 0)
        XCTAssertLessThan(drop.neckHalfWidth, drop.bounds.width * 0.3)
        XCTAssertGreaterThan(drop.bellyY, drop.neckY)
        XCTAssertGreaterThan(drop.corner, drop.bounds.height * 0.3)
        let finalRect = CGRect(x: 0, y: 0, width: 440, height: 350)
        let final = CompanionGeometry.liquidMetrics(in: finalRect, reveal: 1, activity: 0)
        XCTAssertEqual(final.bounds, finalRect)
        XCTAssertEqual(final.neckHalfWidth, 220)
        XCTAssertEqual(final.capHalfWidth, 186, accuracy: 0.001)
        XCTAssertEqual(final.corner, 34, accuracy: 0.001)
        let idle = CompanionGeometry.liquidMetrics(in: CGRect(x: 0, y: 0, width: 124, height: 24), reveal: 0, activity: 0)
        XCTAssertEqual(idle.bounds, CGRect(x: 10, y: 3, width: 104, height: 18))
    }

    func testCompactIslandPillStaysCentredInsideDifferentMenuBarHeights() {
        for height in [CGFloat(18), 22, 24, 32, 48] {
            let metrics = CompanionGeometry.liquidMetrics(in: CGRect(x: 0, y: 0, width: 124, height: height),
                                                           reveal: 0, activity: 0, anchorHeight: height)
            XCTAssertEqual(metrics.bounds.midX, 62, accuracy: 0.001)
            XCTAssertEqual(metrics.bounds.midY, height / 2, accuracy: 0.001)
            XCTAssertGreaterThan(metrics.bounds.minY, 0)
            XCTAssertLessThan(metrics.bounds.maxY, height)
        }
    }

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
            XCTAssertEqual(frame.maxY, 1000)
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
        XCTAssertEqual(frame.maxY, 880)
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
        XCTAssertEqual(full.maxY, 880)
    }

    func testSmallScreensClampThePanelWithoutChangingItsTopAnchor() {
        let screen = CGRect(x: 40, y: -70, width: 180, height: 140)
        let visible = CGRect(x: 40, y: -70, width: 180, height: 116)
        for (expanded, busy) in [(false, false), (false, true), (true, false)] {
            let frame = CompanionGeometry.frame(screenFrame: screen, visibleFrame: visible,
                                                 safeAreaTop: 0, expanded: expanded, busy: busy)
            XCTAssertEqual(frame.maxY, screen.maxY)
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
        XCTAssertEqual(frame.maxY, screen.maxY)
    }

    func testIdleHandleIsVerticallyCentredInTheMeasuredMenuBar() {
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        for height in [CGFloat(22), 24, 28, 32] {
            let frame = CompanionGeometry.frame(screenFrame: screen, visibleFrame: screen,
                                                 safeAreaTop: 0, expanded: false, busy: false,
                                                 menuBarHeight: height)
            XCTAssertEqual(frame.midX, screen.midX)
            XCTAssertEqual(frame.midY, screen.maxY - height / 2)
            XCTAssertEqual(frame.height, height)
            XCTAssertEqual(frame.maxY, screen.maxY)
        }
    }

    func testPointerAtTheExactTopEdgeActivatesTheCentredHandle() {
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let anchor = CompanionGeometry.frame(screenFrame: screen, visibleFrame: screen,
                                              safeAreaTop: 0, expanded: false, busy: false)
        let band = CompanionGeometry.activationRect(screenFrame: screen, visibleFrame: screen, safeAreaTop: 0)
        let point = CGPoint(x: screen.midX, y: screen.maxY)
        XCTAssertFalse(anchor.contains(point), "Foundation excludes the maximum edge; this was the original dead strip")
        XCTAssertTrue(CompanionGeometry.containsInclusive(point, in: band))
        XCTAssertTrue(CompanionGeometry.containsPointer(point, panelFrame: anchor, screenFrame: screen,
                                                       visibleFrame: screen, safeAreaTop: 0))
        XCTAssertFalse(CompanionGeometry.containsPointer(CGPoint(x: band.maxX + 0.1, y: screen.maxY),
                                                        panelFrame: anchor, screenFrame: screen,
                                                        visibleFrame: screen, safeAreaTop: 0))
    }

    func testNotchedTopEdgeActivatesWithoutPlacingPixelsInsideTheCamera() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 944)
        let anchor = CompanionGeometry.frame(screenFrame: screen, visibleFrame: visible,
                                              safeAreaTop: 38, expanded: false, busy: false,
                                              menuBarHeight: 38)
        XCTAssertEqual(anchor.maxY, 941)
        XCTAssertEqual(anchor.height, 24, "The camera offset must not be counted a second time")
        let band = CompanionGeometry.activationRect(screenFrame: screen, visibleFrame: visible,
                                                     safeAreaTop: 38, menuBarHeight: 38)
        XCTAssertTrue(CompanionGeometry.containsInclusive(CGPoint(x: screen.midX, y: screen.maxY), in: band))
        XCTAssertTrue(CompanionGeometry.containsInclusive(CGPoint(x: screen.midX, y: anchor.midY), in: band))
        XCTAssertFalse(CompanionGeometry.containsInclusive(CGPoint(x: screen.midX + 120, y: screen.maxY), in: band))
    }

    func testActivationUsesGlobalCoordinatesOnANegativeOriginDisplay() {
        let screen = CGRect(x: -1920, y: -300, width: 1920, height: 1080)
        let anchor = CompanionGeometry.frame(screenFrame: screen, visibleFrame: screen,
                                              safeAreaTop: 0, expanded: false, busy: false)
        XCTAssertTrue(CompanionGeometry.containsPointer(CGPoint(x: -960, y: 780), panelFrame: anchor,
                                                       screenFrame: screen, visibleFrame: screen, safeAreaTop: 0))
        XCTAssertFalse(CompanionGeometry.containsPointer(CGPoint(x: 960, y: 780), panelFrame: anchor,
                                                        screenFrame: screen, visibleFrame: screen, safeAreaTop: 0))
    }

    func testExpandedPanelAndActivationBandKeepOneContinuousHoverArea() {
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let panel = CompanionGeometry.frame(screenFrame: screen, visibleFrame: screen,
                                             safeAreaTop: 0, expanded: true, busy: false)
        for point in [CGPoint(x: 800, y: 1000), CGPoint(x: 800, y: 990),
                      CGPoint(x: panel.minX, y: panel.midY), CGPoint(x: panel.maxX, y: panel.minY)] {
            XCTAssertTrue(CompanionGeometry.containsPointer(point, panelFrame: panel, screenFrame: screen,
                                                           visibleFrame: screen, safeAreaTop: 0))
        }
        XCTAssertFalse(CompanionGeometry.containsPointer(CGPoint(x: panel.maxX + 1, y: panel.midY),
                                                        panelFrame: panel, screenFrame: screen,
                                                        visibleFrame: screen, safeAreaTop: 0))
    }

    func testInvalidAndTinyGeometryNeverCreatesAnInfiniteActivationArea() {
        XCTAssertEqual(CompanionGeometry.frame(screenFrame: .null, visibleFrame: .zero,
                                               safeAreaTop: 0, expanded: false, busy: false), .zero)
        XCTAssertEqual(CompanionGeometry.activationRect(screenFrame: .zero, visibleFrame: .zero,
                                                        safeAreaTop: 0), .zero)
        XCTAssertFalse(CompanionGeometry.containsInclusive(CGPoint(x: CGFloat.nan, y: 0), in: CGRect(x: 0, y: 0, width: 10, height: 10)))
        XCTAssertFalse(CompanionGeometry.containsInclusive(.zero, in: .zero))
        let tiny = CGRect(x: 2, y: 4, width: 0.5, height: 0.5)
        let frame = CompanionGeometry.frame(screenFrame: tiny, visibleFrame: tiny,
                                             safeAreaTop: 0, expanded: true, busy: true)
        XCTAssertTrue(tiny.contains(frame))
        XCTAssertEqual(CompanionGeometry.handleHeight(safeAreaTop: 0, menuBarHeight: .infinity), 24)
    }
}
