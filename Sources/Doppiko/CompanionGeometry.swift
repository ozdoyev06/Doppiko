import CoreGraphics
import Foundation

/// One shared top anchor lets the floating companion change size without
/// jumping between unrelated windows. Coordinates are global AppKit points.
enum CompanionGeometry {
    static func frame(screenFrame: CGRect, visibleFrame: CGRect, safeAreaTop: CGFloat,
                      expanded: Bool, busy: Bool) -> CGRect {
        let screen = screenFrame.standardized
        guard screen.minX.isFinite, screen.minY.isFinite,
              screen.width.isFinite, screen.height.isFinite,
              screen.width > 0, screen.height > 0 else { return .zero }

        let preferred: CGSize
        if expanded { preferred = CGSize(width: 440, height: 350) }
        else if busy { preferred = CGSize(width: 224, height: 44) }
        else { preferred = CGSize(width: 124, height: 24) }

        // A conventional display keeps the handle inside the menu bar. On a
        // notched Mac, place its top below the camera's protected area.
        let topInset = safeAreaTop.isFinite && safeAreaTop > 0 ? safeAreaTop + 3 : 2
        let top = screen.maxY - min(topInset, max(0, screen.height - 1))
        let visibleHeight = visibleFrame.height.isFinite && visibleFrame.height > 0
            ? min(screen.height, visibleFrame.height) : screen.height
        let width = min(preferred.width, max(1, screen.width - 24))
        let availableHeight = max(1, min(visibleHeight - 24, top - screen.minY - 12))
        let height = min(preferred.height, availableHeight)
        return CGRect(x: screen.midX - width / 2, y: top - height, width: width, height: height)
    }
}
