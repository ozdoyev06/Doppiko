import CoreGraphics
import Foundation

/// One shared top anchor lets the floating companion change size without
/// jumping between unrelated windows. Coordinates are global AppKit points.
enum CompanionGeometry {
    static let preferredContentSize = CGSize(width: 440, height: 350)
    static let preferredHandleWidth: CGFloat = 124

    /// A symmetric ease gives the neck time to form. An aggressive ease-out
    /// spent nearly the entire reveal at card size, which looked like a snap.
    static func liquidEase(_ progress: CGFloat) -> CGFloat {
        let t = progress.isFinite ? min(1, max(0, progress)) : 1
        return t * t * (3 - 2 * t)
    }

    static func interpolate(_ start: CGRect, _ end: CGRect, progress: CGFloat) -> CGRect {
        let t = progress.isFinite ? min(1, max(0, progress)) : 1
        return CGRect(x: start.minX + (end.minX - start.minX) * t,
                      y: start.minY + (end.minY - start.minY) * t,
                      width: start.width + (end.width - start.width) * t,
                      height: start.height + (end.height - start.height) * t)
    }

    static func liquidMetrics(in rect: CGRect, reveal: CGFloat, activity: CGFloat,
                              hover: CGFloat = 0, anchorHeight: CGFloat = 24) -> CompanionLiquidMetrics {
        let p = min(1, max(0, reveal)), a = min(1, max(0, activity))
        let handleWidth = min(104 + 4 * min(1, max(0, hover)), max(1, rect.width - 16))
        let handleHeight = min(18, max(10, anchorHeight - 6))
        let handle = CGRect(x: rect.midX - handleWidth / 2, y: max(0, (anchorHeight - handleHeight) / 2),
                            width: handleWidth, height: handleHeight)
        let busy = CGRect(x: 8, y: 4, width: max(1, rect.width - 16), height: max(1, rect.height - 8))
        let base = interpolate(handle, busy, progress: a)
        let bounds = interpolate(base, rect, progress: p)
        let release = liquidEase((p - 0.65) / 0.35)
        let swell = sin(.pi * p)
        let corner = min(bounds.width / 2, bounds.height / 2,
                         base.height / 2 * (1 - p) + 34 * p + swell * min(56, bounds.height * 0.32))
        let baseCap = max(0, base.width / 2 - base.height / 2)
        let cap = baseCap + (max(0, bounds.width / 2 - corner) - baseCap) * release
        let neck = base.width / 2 + (bounds.width / 2 - base.width / 2) * release
        let stem = min(bounds.height * 0.32, base.height / 2 + swell * min(22, bounds.height * 0.18))
        let neckY = bounds.minY + stem + (corner - stem) * release
        return CompanionLiquidMetrics(bounds: bounds, capHalfWidth: cap, neckHalfWidth: neck,
                                       neckY: neckY, bellyY: max(neckY, bounds.maxY - corner),
                                       corner: corner)
    }

    static func frame(screenFrame: CGRect, visibleFrame: CGRect, safeAreaTop: CGFloat,
                      expanded: Bool, busy: Bool, menuBarHeight: CGFloat = 24) -> CGRect {
        let screen = screenFrame.standardized
        guard screen.minX.isFinite, screen.minY.isFinite,
              screen.width.isFinite, screen.height.isFinite,
              screen.maxX.isFinite, screen.maxY.isFinite,
              screen.width > 0, screen.height > 0 else { return .zero }

        let hasCameraInset = safeAreaTop.isFinite && safeAreaTop > 0
        let anchorHeight = handleHeight(safeAreaTop: safeAreaTop, menuBarHeight: menuBarHeight)

        let preferred: CGSize
        if expanded { preferred = preferredContentSize }
        else if busy { preferred = CGSize(width: 224, height: 44) }
        else { preferred = CGSize(width: preferredHandleWidth, height: anchorHeight) }

        // The idle surface is centred inside the actual menu-bar height. Its
        // window touches the screen edge: the former two-point offset placed
        // the visible handle too low and left an unreachable strip above it.
        // A camera cutout has no drawable centre; keep the surface below it.
        let topInset = hasCameraInset ? safeAreaTop + 3 : 0
        let smallestHeight = min(1, screen.height)
        let top = screen.maxY - min(topInset, max(0, screen.height - smallestHeight))
        let visibleHeight = visibleFrame.height.isFinite && visibleFrame.height > 0
            ? min(screen.height, visibleFrame.height) : screen.height
        let width = min(preferred.width, max(min(1, screen.width), screen.width - 24))
        let bottomMargin = min(12, max(0, screen.height - smallestHeight))
        let availableHeight = max(smallestHeight, min(visibleHeight - min(24, visibleHeight / 2),
                                                    top - screen.minY - bottomMargin))
        let height = min(preferred.height, availableHeight)
        return CGRect(x: screen.midX - width / 2, y: top - height, width: width, height: height)
    }

    static func handleHeight(safeAreaTop: CGFloat, menuBarHeight: CGFloat = 24) -> CGFloat {
        // The cutout already contributes its full protected height above the
        // surface. Do not count it twice by adding a second tall menu row.
        if safeAreaTop.isFinite && safeAreaTop > 0 { return 24 }
        return menuBarHeight.isFinite && menuBarHeight > 0 ? min(48, max(18, menuBarHeight)) : 24
    }

    /// The activation band reaches the physical top edge even when a camera
    /// cutout separates it from the visible handle. It is intentionally
    /// independent of an in-flight panel-resize animation.
    static func activationRect(screenFrame: CGRect, visibleFrame: CGRect, safeAreaTop: CGFloat,
                               menuBarHeight: CGFloat = 24) -> CGRect {
        let screen = screenFrame.standardized
        let anchor = frame(screenFrame: screenFrame, visibleFrame: visibleFrame,
                           safeAreaTop: safeAreaTop, expanded: false, busy: false,
                           menuBarHeight: menuBarHeight)
        guard anchor.width > 0, anchor.height > 0, screen.maxY.isFinite else { return .zero }
        let left = max(screen.minX, anchor.minX - 8)
        let right = min(screen.maxX, anchor.maxX + 8)
        return CGRect(x: left, y: anchor.minY, width: right - left, height: screen.maxY - anchor.minY)
    }

    /// CGRect.contains excludes maxX/maxY. Those are real pointer positions at
    /// display edges, so hover handling must use closed bounds instead.
    static func containsInclusive(_ point: CGPoint, in rect: CGRect) -> Bool {
        guard point.x.isFinite, point.y.isFinite, rect.minX.isFinite, rect.minY.isFinite,
              rect.maxX.isFinite, rect.maxY.isFinite, rect.width > 0, rect.height > 0 else { return false }
        return point.x >= rect.minX && point.x <= rect.maxX
            && point.y >= rect.minY && point.y <= rect.maxY
    }

    static func containsPointer(_ point: CGPoint, panelFrame: CGRect, screenFrame: CGRect,
                                visibleFrame: CGRect, safeAreaTop: CGFloat,
                                menuBarHeight: CGFloat = 24) -> Bool {
        containsInclusive(point, in: panelFrame)
            || containsInclusive(point, in: activationRect(screenFrame: screenFrame, visibleFrame: visibleFrame,
                                                           safeAreaTop: safeAreaTop, menuBarHeight: menuBarHeight))
    }
}

/// Path landmarks are pure geometry so the actual neck and its endpoints can
/// be tested independently from the window server and SwiftUI animation.
struct CompanionLiquidMetrics: Equatable {
    var bounds: CGRect
    var capHalfWidth: CGFloat
    var neckHalfWidth: CGFloat
    var neckY: CGFloat
    var bellyY: CGFloat
    var corner: CGFloat
}
