import CoreGraphics
import Foundation
import ImageIO

/// Compare coarse scene content, not JPEG bytes, pointer motion, or the frame timestamp.
struct GameSceneProgress {
    private var recentDestinations: [[UInt8]] = []

    private var anchor: (pixels: [UInt8], display: CGDirectDisplayID, bounds: CGRect, time: Date, pid: pid_t?)?

    mutating func unchangedSeconds(_ frame: DesktopSnapshot, owner: pid_t?) -> Int? {
        guard let pixels = Self.thumbnail(frame) else { anchor = nil; return nil }
        guard let anchor, anchor.display == frame.displayID, anchor.bounds == frame.displayBounds,
              anchor.pid == owner, frame.capturedAt >= anchor.time, !Self.differs(anchor.pixels, pixels) else {
            self.anchor = (pixels, frame.displayID, frame.displayBounds, frame.capturedAt, owner)
            return nil
        }
        return Int(frame.capturedAt.timeIntervalSince(anchor.time))
    }

    static func changesGameUI(_ action: [String: Any]) -> Bool {
        if action["action"] as? String == "batch" {
            return (action["actions"] as? [[String: Any]])?.contains(where: changesGameUI) == true
        }
        return ["click", "double_click", "key", "keypress", "drag", "scroll"].contains(action["action"] as? String ?? "")
    }

    mutating func observe(before: DesktopSnapshot, after: DesktopSnapshot) -> Bool {
        guard before.displayBounds == after.displayBounds, before.displayID == after.displayID,
              let old = Self.thumbnail(before), let new = Self.thumbnail(after),
              Self.differs(old, new), !recentDestinations.contains(where: { !Self.differs($0, new) }) else { return false }
        recentDestinations.append(new)
        if recentDestinations.count > 12 { recentDestinations.removeFirst() }
        return true
    }

    private static func differs(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        zip(a, b).filter { abs(Int($0) - Int($1)) >= 18 }.count >= 12
    }

    private static func thumbnail(_ snapshot: DesktopSnapshot) -> [UInt8]? {
        guard let source = CGImageSourceCreateWithData(snapshot.jpegData as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0,
                [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 32] as CFDictionary)
        else { return nil }
        var pixels = [UInt8](repeating: 0, count: 32 * 18)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 32, height: 18, bitsPerComponent: 8,
                bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 18))
            return true
        }
        return drawn ? pixels : nil
    }
}
