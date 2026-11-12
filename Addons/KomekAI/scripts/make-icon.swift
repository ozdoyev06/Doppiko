#!/usr/bin/env swift
import AppKit
import Foundation

// Original Komek head silhouette and three tracking points. All geometry is
// drawn directly at each resolution; no stock symbol or logo is embedded.
guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift scripts/make-icon.swift /path/to/AppIcon.icns\n", stderr)
    exit(2)
}
let files = FileManager.default
let output = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
try files.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
let temporary = files.temporaryDirectory.appendingPathComponent("komek-icon-\(UUID().uuidString)")
let iconset = temporary.appendingPathComponent("AppIcon.iconset")
try files.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? files.removeItem(at: temporary) }

func render(pixels: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw CocoaError(.fileWriteUnknown)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphics
    graphics.imageInterpolation = .high
    graphics.cgContext.clear(CGRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels)))
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(pixels) / 1024)
    transform.concat()
    let tile = NSBezierPath(roundedRect: NSRect(x: 74, y: 74, width: 876, height: 876), xRadius: 196, yRadius: 196)
    NSGradient(colors: [NSColor(calibratedWhite: 0.13, alpha: 1),
                        NSColor(calibratedWhite: 0.065, alpha: 1),
                        NSColor(calibratedWhite: 0.025, alpha: 1)])?.draw(in: tile, angle: -75)
    // A gently leaning crown and a rounded, tapered jaw give the mark its own
    // silhouette. The asymmetric contour avoids a stock face-scan frame.
    let head = NSBezierPath()
    head.move(to: NSPoint(x: 496, y: 790))
    head.curve(to: NSPoint(x: 730, y: 606), controlPoint1: NSPoint(x: 644, y: 811), controlPoint2: NSPoint(x: 730, y: 734))
    head.curve(to: NSPoint(x: 703, y: 431), controlPoint1: NSPoint(x: 730, y: 550), controlPoint2: NSPoint(x: 726, y: 478))
    head.curve(to: NSPoint(x: 524, y: 259), controlPoint1: NSPoint(x: 663, y: 342), controlPoint2: NSPoint(x: 595, y: 259))
    head.curve(to: NSPoint(x: 328, y: 422), controlPoint1: NSPoint(x: 446, y: 259), controlPoint2: NSPoint(x: 365, y: 339))
    head.curve(to: NSPoint(x: 294, y: 606), controlPoint1: NSPoint(x: 305, y: 476), controlPoint2: NSPoint(x: 294, y: 549))
    head.curve(to: NSPoint(x: 496, y: 790), controlPoint1: NSPoint(x: 294, y: 714), controlPoint2: NSPoint(x: 363, y: 777))
    head.close()
    head.lineWidth = 31
    head.lineJoinStyle = .round
    NSColor(calibratedWhite: 0.91, alpha: 1).setStroke()
    head.stroke()

    // Three separate landmarks form a quiet triangular tracking signature.
    // They remain monochrome and deliberately have no connecting mesh.
    NSColor(calibratedWhite: 0.95, alpha: 1).setFill()
    for point in [NSPoint(x: 419, y: 574), NSPoint(x: 606, y: 574), NSPoint(x: 517, y: 452)] {
        NSBezierPath(ovalIn: NSRect(x: point.x - 20, y: point.y - 20, width: 40, height: 40)).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    return png
}

for (name, pixels) in [("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
                       ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
                       ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
                       ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
                       ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)] {
    try render(pixels: pixels).write(to: iconset.appendingPathComponent(name))
}
let converter = Process()
converter.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
converter.arguments = ["--convert", "icns", "--output", output.path, iconset.path]
try converter.run()
converter.waitUntilExit()
guard converter.terminationStatus == 0 else { exit(converter.terminationStatus) }
print("Icon: \(output.path)")
