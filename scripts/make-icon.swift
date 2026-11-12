#!/usr/bin/env swift
import AppKit
import Foundation

// Dimension's monochrome, code-native icon. The cursor triangle geometry is
// adapted from farzaa/clicky (copyright 2026 Farza, MIT). The complete license
// is included in the app's Resources/ThirdPartyNotices.txt.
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
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(pixels) / 1024)
    transform.concat()

    let tile = NSBezierPath(roundedRect: NSRect(x: 74, y: 74, width: 876, height: 876), xRadius: 196, yRadius: 196)
    NSColor(calibratedWhite: 10 / 255.0, alpha: 1).setFill()
    tile.fill()
    NSColor(calibratedWhite: 229 / 255.0, alpha: 0.23).setStroke()
    tile.lineWidth = 2.0
    tile.stroke()

    let inset = NSBezierPath(roundedRect: NSRect(x: 98, y: 98, width: 828, height: 828), xRadius: 177, yRadius: 177)
    NSColor(calibratedWhite: 22 / 255.0, alpha: 1).setFill()
    inset.fill()

    NSGraphicsContext.saveGraphicsState()
    let cursorTransform = NSAffineTransform()
    cursorTransform.translateX(by: 496, yBy: 510)
    cursorTransform.rotate(byDegrees: 35)
    cursorTransform.concat()
    let size: CGFloat = 390
    let height = size * sqrt(3.0) / 2.0
    let cursor = NSBezierPath()
    cursor.move(to: NSPoint(x: 0, y: height / 1.5))
    cursor.line(to: NSPoint(x: -size / 2, y: -height / 3))
    cursor.line(to: NSPoint(x: size / 2, y: -height / 3))
    cursor.close()
    NSColor(calibratedWhite: 237 / 255.0, alpha: 1).setFill()
    cursor.fill()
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
