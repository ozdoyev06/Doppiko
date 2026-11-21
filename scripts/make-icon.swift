import AppKit

// Generate all Dock and Finder sizes with the same vector used on the desktop.
@main
struct IconGenerator {
    static func main() throws {
        let fileManager = FileManager.default
        guard (2...3).contains(CommandLine.arguments.count) else {
            fputs("Usage: make-icon /path/to/AppIcon.icns [preview.png]\n", stderr)
            exit(2)
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
        let preview = CommandLine.arguments.count == 3 ? URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL : nil
        try fileManager.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let work = fileManager.temporaryDirectory.appendingPathComponent("doppiko-icon-\(UUID().uuidString)", isDirectory: true)
        let iconset = work.appendingPathComponent("AppIcon.iconset", isDirectory: true)
        try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }

        let variants: [(String, Int)] = [
            ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
            ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
            ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
            ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
            ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
        ]
        for (name, pixels) in variants {
            try iconPNG(pixels: pixels).write(to: iconset.appendingPathComponent(name))
        }
        let converter = Process()
        converter.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
        converter.arguments = ["--convert", "icns", "--output", output.path, iconset.path]
        try converter.run()
        converter.waitUntilExit()
        guard converter.terminationStatus == 0 else { exit(converter.terminationStatus) }
        if let preview {
            try fileManager.createDirectory(at: preview.deletingLastPathComponent(), withIntermediateDirectories: true)
            try iconPNG(pixels: 1024).write(to: preview)
        }
        print("Icon: \(output.path)")
    }

    static func iconPNG(pixels: Int) throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw NSError(domain: "DoppikoIcon", code: 1)
        }
        let context = graphics.cgContext
        context.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        context.setFillColor(CGColor(gray: 0.025, alpha: 1))
        context.addPath(CGPath(roundedRect: CGRect(x: 74, y: 74, width: 876, height: 876),
                               cornerWidth: 196, cornerHeight: 196, transform: nil))
        context.fillPath()
        context.translateBy(x: 210, y: 799)
        context.scaleBy(x: 20, y: -20)
        DoppikoMarker.draw(in: context, solid: CGColor(srgbRed: 1, green: 0.964, blue: 0.886, alpha: 1))
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "DoppikoIcon", code: 3)
        }
        return data
    }
}
