import AppKit
import CoreGraphics
import Foundation
import ImageIO

struct PointerSample: Codable, Equatable {
    let x: Double
    let y: Double
    let elapsed: Double
}

struct DesktopSnapshot {
    let jpegData: Data
    let width: Int
    let height: Int
    /// Quartz global coordinates: top-left origin, logical display points.
    let displayBounds: CGRect
    let displayID: CGDirectDisplayID
    /// Cursor and trail use image pixels, not Retina backing pixels.
    let cursor: CGPoint
    let trail: [PointerSample]
    let capturedAt: Date
    // Defaults preserve the existing memberwise initializer used by geometry tests.
    var guideWindows: [GuideWindow]?
    var focusJPEGData: Data? = nil
    /// Exact focus crop rectangle in the FULL screenshot's pixel coordinates.
    var focusRegion: CGRect? = nil
    /// Selected from the original dense path, before screenshot decimation.
    var gestureLoopBounds: CGRect? = nil
    var gestureDetailSamples: [PointerSample]? = nil
    var gestureRegions: [PointerGestureRegion] = []
    var holdPath: [PointerSample] = []
    var focusImages: [DesktopFocusImage] = []
    var allFocusImages: [DesktopFocusImage] {
        if !focusImages.isEmpty { return focusImages }
        guard let data = focusJPEGData, let region = focusRegion else { return [] }
        return [.init(data: data, region: region, objectIndices: [])]
    }
    var dataURL: String { "data:image/jpeg;base64," + jpegData.base64EncodedString() }
    var focusDataURL: String? { focusJPEGData.map { "data:image/jpeg;base64," + $0.base64EncodedString() } }
    var pointingDescription: String { gestureDescription }
    var gestureDescription: String {
        let selection = PointerGestureSelection(samples: gestureDetailSamples ?? trail)
        let regions = gestureRegions.isEmpty ? selection.regions : gestureRegions
        let recent = selection.selectedSamples
        let loopBounds = gestureLoopBounds ?? regions.last(where: { $0.kind == .loop })?.bounds ?? selection.loopBounds
        let samples: [PointerSample]
        if recent.count > 24 {
            samples = (0..<24).map { recent[Int((Double($0) * Double(recent.count - 1) / 23).rounded())] }
        } else { samples = recent }
        func rectText(_ rect: CGRect) -> String {
            "x=\(Int(rect.minX.rounded())), y=\(Int(rect.minY.rounded())), width=\(Int(rect.width.rounded())), height=\(Int(rect.height.rounded()))"
        }
        let points = samples.map { "(\(Int($0.x.rounded())),\(Int($0.y.rounded())))@\(String(format: "%.2f", $0.elapsed))s" }.joined(separator: "; ")
        var description = "FULL screenshot \(width)x\(height) pixels. All desktop actions must use this full-image coordinate system. Release cursor=(\(Int(cursor.x.rounded())),\(Int(cursor.y.rounded()))). The images contain clean screen pixels; the gesture is supplied only as coordinates, not painted over the target. "
        if holdPath.count > 1 {
            let timeline = holdPath.map { String(Int($0.x.rounded())) + "," + String(Int($0.y.rounded())) + "@" + String(Int(($0.elapsed * 1000).rounded())) }.joined(separator:" ")
            description += "Physical pointer journey during speech (x,y@milliseconds, chronological): [" + timeline + "]. Use its timing and the separate object contours to resolve repeated references such as this, then that. "
        }
        if let bounds = PointerGestureGeometry.boundingBox(recent.map { CGPoint(x: $0.x, y: $0.y) }) { description += "Selected gesture bounds: \(rectText(bounds)). " }
        if regions.count > 1 {
            description += "The user ALREADY indicated \(regions.count) distinct objects in this utterance, in chronological order. For a comparison use ALL these regions, rather than asking which second object they mean. Approach/travel strokes are not object boundaries. "
            for (index, region) in regions.prefix(32).enumerated() {
                description += "Object \(index + 1): \(region.kind == .loop ? "CLOSED LOOP" : region.kind.rawValue.uppercased()) [\(rectText(region.bounds))], indicated at \(String(format: "%.2f", region.startedAt))–\(String(format: "%.2f", region.endedAt))s. "
                if region.kind == .loop {
                    let path = region.samples.map { String(Int($0.x.rounded())) + "," + String(Int($0.y.rounded())) }.joined(separator:" ")
                    description += "Pointer contour in travel order (full-frame pixels): [" + path + "]. "
                }
            }
            if regions.count > 32 { description += "Use read_pointing to inspect all remaining indicated objects in order. " }
        } else if let region = regions.first, region.kind != .loop {
            description += "Object 1: \(region.kind.rawValue.uppercased()) [\(rectText(region.bounds))]. The user deliberately indicated this object. "
        } else if let loop = loopBounds {
            description += "The most recent completed CLOSED LOOP covers: \(rectText(loop)). This loop remains the indicated region even if I paused speaking or moved the cursor after circling. The approach/travel stroke before that loop is not its boundary. "
        } else { description += "No closed loop detected. The release cursor is context for deictic requests such as 'here'. For a named object, locate the object itself in the full screenshot; the current mouse position is not its location. " }
        description += "Timed selected gesture samples (seconds since hold began): [\(points)]. "
        for (index, image) in allFocusImages.enumerated() {
            let region = image.region
            let label = index == 0 ? "SECOND" : "\(index + 2)th"
            let objects = image.objectIndices.isEmpty ? "" : " for indicated object(s) " + image.objectIndices.map(String.init).joined(separator: ", ")
            description += "The \(label) image is an unmarked high-resolution zoom\(objects) of original screen pixels covering FULL-image rectangle [\(rectText(region))]. It has no gesture paint hiding the target. Convert back to FULL-image coordinates: fullX=\(String(format: "%.2f", region.minX))+normalizedZoomX*\(String(format: "%.2f", region.width)); fullY=\(String(format: "%.2f", region.minY))+normalizedZoomY*\(String(format: "%.2f", region.height)). Never send raw zoom-image pixel coordinates to desktop actions. "
        }
        return description
    }
    func annotationPoint(x: Double, y: Double) throws -> CGPoint {
        if (0...1).contains(x), (0...1).contains(y), x != x.rounded() || y != y.rounded() {
            throw DesktopError.invalidAction("These look like normalized coordinates. Inspect the full screenshot and return the object's location in pixels on the " + String(width) + " × " + String(height) + " frame.")
        }
        return try globalPoint(x: x, y: y)
    }
    func globalPoint(x: Double, y: Double) throws -> CGPoint {
        guard x.isFinite, y.isFinite, width > 0, height > 0,
              x >= 0, y >= 0, x < Double(width), y < Double(height) else { throw DesktopError.invalidCoordinates }
        return CGPoint(x: displayBounds.minX + x / Double(width) * displayBounds.width,
                       y: displayBounds.minY + y / Double(height) * displayBounds.height)
    }
}

extension DesktopSnapshot {
    static func pixelValue(_ value: Any?) -> CGFloat? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return CGFloat(n.doubleValue)
    }

    func imageRect(_ fields: [String: Any], minimumSize: CGFloat = 1) throws -> CGRect {
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        guard let x = Self.pixelValue(fields["x"]), let y = Self.pixelValue(fields["y"]),
              let w = Self.pixelValue(fields["width"]), let h = Self.pixelValue(fields["height"]),
              x >= 0, y >= 0, w >= minimumSize, h >= minimumSize,
              x + w <= frame.width, y + h <= frame.height else {
            throw DesktopError.invalidAction("Use a rectangle fully inside the observed screenshot, in pixels.")
        }
        return CGRect(x: x, y: y, width: w, height: h).integral
    }

    func croppedImage(_ rect: CGRect) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let full = CGImageSourceCreateImageAtIndex(source, 0, nil), full.width == width, full.height == height,
              let crop = full.cropping(to: rect) else { throw DesktopError.captureFailed }
        return crop
    }

    /// Materialize only the requested pixels of this observed frame.
    @MainActor func copyImageRegion(_ fields: [String: Any], to pasteboard: NSPasteboard) throws -> String {
        let crop = try croppedImage(imageRect(fields))
        let bitmap = NSBitmapImageRep(cgImage: crop)
        let item = NSPasteboardItem()
        guard let png = bitmap.representation(using: .png, properties: [:]), let tiff = bitmap.tiffRepresentation,
              item.setData(png, forType: .png), item.setData(tiff, forType: .tiff) else { throw DesktopError.captureFailed }
        try Task.checkCancellation()
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard pasteboard.writeObjects([item]), pasteboard.data(forType: .png) == png else {
            throw DesktopError.invalidAction("The clipboard changed or could not store the screenshot.")
        }
        return "Copied the selected " + String(crop.width) + "×" + String(crop.height) + " image to the Mac clipboard. Attachment and delivery still require separate steps."
    }
}

/// Select the last completed loop from the whole bounded hold, including a loop
/// followed by a stationary pause or a later trip away from the target.
struct PointerGestureSelection {
    let samples: [PointerSample]
    let loopRange: ClosedRange<Int>?
    let motionEndTime: Double
    init(samples source: [PointerSample]) {
        var moving: [PointerSample] = []
        // At most 25 timer samples/second for the 30-second recording cap,
        // plus the explicit samples taken at press/release.
        for sample in source.suffix(768) where sample.x.isFinite && sample.y.isFinite && sample.elapsed.isFinite {
            if let previous = moving.last, hypot(sample.x - previous.x, sample.y - previous.y) < 0.5 { continue }
            moving.append(sample)
        }
        samples = moving
        motionEndTime = moving.last?.elapsed ?? 0
        loopRange = PointerGestureGeometry(points: moving.map { CGPoint(x: $0.x, y: $0.y) }).closedLoopRange
    }
    var loopBounds: CGRect? {
        guard let loopRange else { return nil }
        return PointerGestureGeometry.boundingBox(samples[loopRange].map { CGPoint(x: $0.x, y: $0.y) })
    }
    var regions: [PointerGestureRegion] {
        var result: [PointerGestureRegion] = [], end = samples.count
        while end >= 6,
              let range = PointerGestureGeometry(points: samples.prefix(end).map { CGPoint(x: $0.x, y: $0.y) }).closedLoopRange {
            let contour = Array(samples[range])
            if let bounds = PointerGestureGeometry.boundingBox(contour.map { CGPoint(x: $0.x, y: $0.y) }) {
                let region = PointerGestureRegion(bounds: bounds, samples: contour,
                    startedAt: contour.first?.elapsed ?? 0, endedAt: contour.last?.elapsed ?? 0)
                if !result.contains(where: { PointerGestureSession.sameObject($0.bounds, bounds) }) { result.insert(region, at: 0) }
            }
            end = range.lowerBound
        }
        return result
    }
    var selectedSamples: [PointerSample] {
        if let loopRange { return Array(samples[loopRange]) }
        return samples.filter { $0.elapsed >= motionEndTime - 3 }
    }
    var contextSamples: [PointerSample] {
        if let loopRange { return samples.enumerated().filter { !loopRange.contains($0.offset) }.map(\.element) }
        return samples.filter { $0.elapsed < motionEndTime - 3 }
    }
}

/// Pure geometry only: no assumptions about which app or icon is underneath.
/// Search end points newest first; accumulate backwards to keep this O(n²).
struct PointerGestureGeometry {
    let points: [CGPoint]
    var closedLoopRange: ClosedRange<Int>? {
        guard points.count >= 6 else { return nil }
        for endIndex in stride(from: points.count - 1, through: 5, by: -1) {
            let end = points[endIndex]
            var minX = end.x, maxX = end.x, minY = end.y, maxY = end.y
            var length = CGFloat.zero
            for start in stride(from: endIndex - 1, through: 0, by: -1) {
                let first = points[start], next = points[start + 1]
                minX = min(minX, first.x); maxX = max(maxX, first.x)
                minY = min(minY, first.y); maxY = max(maxY, first.y)
                length += hypot(first.x - next.x, first.y - next.y)
                guard endIndex - start >= 5, maxX - minX >= 5, maxY - minY >= 5 else { continue }
                let diagonal = hypot(maxX - minX, maxY - minY)
                let closure = hypot(first.x - end.x, first.y - end.y)
                if closure <= max(5, diagonal * 0.30), length >= max(20, diagonal * 2.1) { return start...endIndex }
            }
        }
        return nil
    }
    static func boundingBox(_ points: [CGPoint]) -> CGRect? {
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
