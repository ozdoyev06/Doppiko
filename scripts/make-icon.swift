#!/usr/bin/env swift
import AppKit
import Foundation

// Original Doppiko droplet, drawn as native vector geometry at every icon size.
// The silhouette matches DoppikoDropShape in Theme.swift. No raster artwork,
// external fonts, stock symbols, or third-party logo geometry is required.
let fileManager = FileManager.default
guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift scripts/make-icon.swift /path/to/AppIcon.icns\n", stderr)
    exit(2)
}
let output = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
try fileManager.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
let work = fileManager.temporaryDirectory.appendingPathComponent("doppiko-icon-\(UUID().uuidString)", isDirectory: true)
let iconset = work.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fileManager.removeItem(at: work) }

func iconPNG(pixels: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw NSError(domain: "DoppikoIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create icon bitmap"])
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    context.cgContext.clear(CGRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels)))
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(pixels) / 1024)
    transform.concat()

    // The macOS icon keeps its own quiet black silhouette against either a
    // light or dark Dock. Depth comes from broad tonal changes, not an outline.
    let tileRect = NSRect(x: 74, y: 74, width: 876, height: 876)
    let tile = NSBezierPath(roundedRect: tileRect, xRadius: 196, yRadius: 196)
    NSGraphicsContext.saveGraphicsState()
    let ambient = NSShadow()
    ambient.shadowColor = NSColor.black.withAlphaComponent(0.28)
    ambient.shadowBlurRadius = 24
    ambient.shadowOffset = NSSize(width: 0, height: -12)
    ambient.set()
    NSColor(calibratedWhite: 0.055, alpha: 1).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [
        NSColor(calibratedWhite: 0.12, alpha: 1),
        NSColor(calibratedWhite: 0.075, alpha: 1),
        NSColor(calibratedWhite: 0.035, alpha: 1)
    ])?.draw(in: tile, angle: -70)

    // Convert the UI mark's top-left unit coordinates to AppKit's bottom-left
    // drawing space. The slightly asymmetric apex is Doppiko's own signature.
    let dropRect = NSRect(x: 320, y: 276, width: 384, height: 500)
    func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        NSPoint(x: dropRect.minX + x * dropRect.width,
                y: dropRect.maxY - y * dropRect.height)
    }
    let drop = NSBezierPath()
    drop.move(to: point(0.55, 0.02))
    drop.curve(to: point(0.96, 0.64), controlPoint1: point(0.56, 0.27), controlPoint2: point(0.94, 0.39))
    drop.curve(to: point(0.5, 0.99), controlPoint1: point(1.0, 0.85), controlPoint2: point(0.78, 0.99))
    drop.curve(to: point(0.04, 0.65), controlPoint1: point(0.22, 0.99), controlPoint2: point(0.01, 0.85))
    drop.curve(to: point(0.55, 0.02), controlPoint1: point(0.05, 0.42), controlPoint2: point(0.4, 0.27))
    drop.close()

    NSGraphicsContext.saveGraphicsState()
    let lift = NSShadow()
    lift.shadowColor = NSColor.black.withAlphaComponent(0.24)
    lift.shadowBlurRadius = 18
    lift.shadowOffset = NSSize(width: 0, height: -10)
    lift.set()
    NSColor(calibratedWhite: 0.91, alpha: 1).setFill()
    drop.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    drop.addClip()
    NSGradient(colors: [
        NSColor(calibratedWhite: 0.995, alpha: 1),
        NSColor(calibratedWhite: 0.94, alpha: 1),
        NSColor(calibratedWhite: 0.77, alpha: 1)
    ])?.draw(from: NSPoint(x: dropRect.minX, y: dropRect.maxY),
             to: NSPoint(x: dropRect.maxX, y: dropRect.minY), options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()

    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "DoppikoIcon", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not encode icon PNG"])
    }
    return data
}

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
print("Icon: \(output.path)")
