import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Run from the repository root:
/// ./scripts/swift.sh compile -parse-as-library scripts/export-character.swift Sources/Doppiko/DoppikoMarker.swift -o .build/export-character
/// .build/export-character brand
@main
struct CharacterExporter {
    static let paper = CGColor(srgbRed: 0.953, green: 0.941, blue: 0.902, alpha: 1)
    static let logoSize = CGSize(width: 456, height: 122)

    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileWriteInvalidFileName) }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fontURL = URL(fileURLWithPath: "film/public/fonts/Geist-SemiBold.ttf")
        guard let provider = CGDataProvider(url: fontURL as CFURL), let cgFont = CGFont(provider) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let word = try wordmark(font: CTFontCreateWithGraphicsFont(cgFont, 86, nil, nil))
        let plates = DoppikoMarker.paths(for: .init())
        let body = svg(plates.body) + " " + svg(DoppikoMarker.contact)
        let cuts = svg(plates.eye) + " " + svg(plates.feather)
        let figure = """
        <path d="\(body)" fill="#fcc348" stroke="#1d1a16" stroke-width="1.15" stroke-linejoin="round"/>
        <path d="\(cuts)" fill="#1d1a16"/>
        """
        func writeSVG(_ name: String, bounds: String, content: String) throws {
            let xml = """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="\(bounds)" role="img" aria-label="Doppiko">
            \(content)
            </svg>
            """
            try xml.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try writeSVG("doppiko-mark.svg", bounds: "-5 -5 43 35", content: figure)
        try writeSVG("doppiko-logo.svg", bounds: "0 0 456 122", content: """
        <g transform="translate(12 32) scale(2.4)">\(figure)</g>
        <path d="\(svg(word))" fill="#1d1a16"/>
        """)
        let logo = try render(width: 912, height: 244) { ctx in
            ctx.scaleBy(x: 2, y: 2)
            ctx.saveGState()
            ctx.translateBy(x: 12, y: 32)
            ctx.scaleBy(x: 2.4, y: 2.4)
            DoppikoMarker.draw(in: ctx)
            ctx.restoreGState()
            ctx.addPath(word)
            ctx.setFillColor(DoppikoMarker.ink)
            ctx.fillPath()
        }
        try writePNG(logo, to: folder.appendingPathComponent("doppiko-logo.png"))
        try preview(in: folder)
    }

    static func wordmark(font: CTFont) throws -> CGPath {
        let text = NSAttributedString(string: "Doppiko", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTKernAttributeName as String): -3.1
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
                let face = SwiftletPose(wing: swoop - press,
                    blink: max(press, SwiftletPose.landingBlink(at: time - 1.76)),
                    beak: time >= 2 && time < 3.52 ? SwiftletPose.voice(at: time - 2) : 0)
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
