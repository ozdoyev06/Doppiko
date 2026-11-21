import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Run from the repository root:
/// ./scripts/swift.sh compile -parse-as-library scripts/export-character.swift Sources/Doppiko/DoppikoMarker.swift -o .build/export-character
/// .build/export-character brand
@main
struct CharacterExporter {
    static let paper = CGColor(srgbRed: 0.065, green: 0.065, blue: 0.085, alpha: 1)

    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileWriteInvalidFileName) }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let asset = URL(fileURLWithPath: "Sources/Doppiko/Resources/GlassFold.png")
        let data = try Data(contentsOf: asset)
        let mark = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 518 532'><image width='518' height='532' href='data:image/png;base64," + data.base64EncodedString() + "'/></svg>"
        try mark.write(to: folder.appendingPathComponent("doppiko-mark.svg"), atomically: true, encoding: .utf8)
        try preview(in: folder)
    }

    static func wordmark(font: CTFont) throws -> CGPath {
        let text = NSAttributedString(string: "Doppiko", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTKernAttributeName as String): -2.4
        ])
        let runs = CTLineGetGlyphRuns(CTLineCreateWithAttributedString(text)) as! [CTRun]
        let word = CGMutablePath()
        for run in runs {
            let n = CTRunGetGlyphCount(run)
            var positions = [CGPoint](repeating: .zero, count: n)
            var glyphs = [CGGlyph](repeating: 0, count: n)
            CTRunGetPositions(run, CFRangeMake(0, 0), &positions)
            CTRunGetGlyphs(run, CFRangeMake(0, 0), &glyphs)
            for (glyph, position) in zip(glyphs, positions) {
                guard let contour = CTFontCreatePathForGlyph(font, glyph, nil) else { throw CocoaError(.fileReadCorruptFile) }
                word.addPath(contour, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                    tx: 114 + position.x, ty: 86 - position.y))
            }
        }
        return word
    }

    static func svg(_ path: CGPath) -> String {
        var segments: [String] = []
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            func xy(_ index: Int) -> String {
                let pt = element.points[index]
                return String(format: "%.3f %.3f", Double(pt.x), Double(pt.y))
            }
            switch element.type {
            case .moveToPoint: segments.append("M" + xy(0))
            case .addLineToPoint: segments.append("L" + xy(0))
            case .addQuadCurveToPoint: segments.append("Q" + xy(0) + " " + xy(1))
            case .addCurveToPoint: segments.append("C" + xy(0) + " " + xy(1) + " " + xy(2))
            case .closeSubpath: segments.append("Z")
            @unknown default: break
            }
        }
        return segments.joined(separator: " ")
    }

    static func render(width: Int, height: Int, paint: (CGContext) -> Void) throws -> CGImage {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        paint(ctx)
        guard let image = ctx.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return image
    }

    static func writePNG(_ image: CGImage, to file: URL) throws {
        guard let sink = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(sink, image, nil)
        guard CGImageDestinationFinalize(sink) else { throw CocoaError(.fileWriteUnknown) }
    }

    static func preview(in folder: URL) throws {
        let frames = 100, fps = 25.0
        let url = folder.appendingPathComponent("doppiko-motion.gif")
        guard let sink = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationSetProperties(sink, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for frame in 0..<frames {
            try autoreleasepool {
                let time = Double(frame) / fps
                func beat(_ start: Double, _ duration: Double) -> CGFloat {
                    let progress = (time - start) / duration
                    return (0...1).contains(progress) ? CGFloat(pow(sin(.pi * progress), 2)) : 0
                }
                let swoop = beat(0.2, 1.15), press = beat(1.4, 0.40)
                let face = EchoPose(offset: swoop - press,
                    squeeze: max(press, EchoPose.landingPulse(at: time - 1.76)),
                    voiceLevel: time >= 2 && time < 3.52 ? EchoPose.voice(at: time - 2) : 0)
                let image = try render(width: 440, height: 260) { ctx in
                    ctx.setFillColor(paper)
                    ctx.fill(CGRect(x: 0, y: 0, width: 440, height: 260))
                    ctx.translateBy(x: 152 - swoop * 12, y: 80 - swoop * 10)
                    ctx.rotate(by: -0.09 * swoop)
                    ctx.scaleBy(x: 4.0 + press * 0.1, y: 4.0 - press * 0.45)
                    DoppikoMarker.draw(in: ctx, pose: face)
                }
                CGImageDestinationAddImage(sink, image, [kCGImagePropertyGIFDictionary:
                    [kCGImagePropertyGIFDelayTime: 1 / fps]] as CFDictionary)
            }
        }
        guard CGImageDestinationFinalize(sink) else { throw CocoaError(.fileWriteUnknown) }
    }
}
