#!/usr/bin/env swift
import AppKit
import Foundation

// Original continuous-pointer geometry. It matches CursorBrand.swift exactly;
// neither the mark nor this app icon uses a stock cursor or an SF Symbol.
let fileManager = FileManager.default
guard (2...3).contains(CommandLine.arguments.count) else {
    fputs("Usage: swift scripts/make-icon.swift /path/to/AppIcon.icns [preview.png]\n", stderr)
    exit(2)
}
let output = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let preview = CommandLine.arguments.count == 3 ? URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL : nil
try fileManager.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
let work = fileManager.temporaryDirectory.appendingPathComponent("doppiko-icon-\(UUID().uuidString)", isDirectory: true)
let iconset = work.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fileManager.removeItem(at: work) }

enum CursorPart { case face, fold }

func cursorPath(_ part: CursorPart, in rect: CGRect) -> NSBezierPath {
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        NSPoint(x: rect.minX + x * rect.width, y: rect.maxY - y * rect.height)
    }
    let path = NSBezierPath()
    switch part {
    case .face:
        path.move(to: p(0.176, 0.075))
        path.curve(to: p(0.839, 0.548), controlPoint1: p(0.387, 0.211), controlPoint2: p(0.620, 0.383))
        quad(path, to: p(0.831, 0.574), control: p(0.858, 0.570))
        path.line(to: p(0.563, 0.587))
        path.line(to: p(0.715, 0.846))
        quad(path, to: p(0.704, 0.884), control: p(0.729, 0.870))
        path.line(to: p(0.592, 0.946))
        quad(path, to: p(0.552, 0.935), control: p(0.567, 0.959))
        path.line(to: p(0.393, 0.659))
        path.line(to: p(0.211, 0.815))
        quad(path, to: p(0.178, 0.802), control: p(0.180, 0.842))
        path.line(to: p(0.149, 0.093))
        quad(path, to: p(0.176, 0.075), control: p(0.147, 0.057))
    case .fold:
        path.move(to: p(0.417, 0.529))
        path.line(to: p(0.563, 0.587))
        path.line(to: p(0.715, 0.846))
        quad(path, to: p(0.704, 0.884), control: p(0.729, 0.870))
        path.line(to: p(0.592, 0.946))
        quad(path, to: p(0.552, 0.935), control: p(0.567, 0.959))
        path.line(to: p(0.393, 0.659))
        quad(path, to: p(0.417, 0.529), control: p(0.473, 0.620))
    }
    path.close()
    return path
}

// NSBezierPath has cubic curves; convert each shared quadratic exactly.
func quad(_ path: NSBezierPath, to end: NSPoint, control: NSPoint) {
    let start = path.currentPoint
    path.curve(to: end,
               controlPoint1: NSPoint(x: start.x + (control.x - start.x) * 2 / 3,
                                     y: start.y + (control.y - start.y) * 2 / 3),
               controlPoint2: NSPoint(x: end.x + (control.x - end.x) * 2 / 3,
                                     y: end.y + (control.y - end.y) * 2 / 3))
}

func metal(_ path: NSBezierPath, colors: [CGFloat], in rect: CGRect) {
    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    NSGradient(colors: colors.map { NSColor(calibratedWhite: $0, alpha: 1) })?
        .draw(from: NSPoint(x: rect.minX, y: rect.maxY), to: NSPoint(x: rect.maxX, y: rect.minY),
              options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
    NSGraphicsContext.restoreGraphicsState()
}

func iconPNG(pixels: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw NSError(domain: "DoppikoIcon", code: 1)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    context.cgContext.clear(CGRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels)))
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(pixels) / 1024)
    transform.concat()

    let tileRect = NSRect(x: 74, y: 74, width: 876, height: 876)
    let tile = NSBezierPath(roundedRect: tileRect, xRadius: 196, yRadius: 196)
    NSGraphicsContext.saveGraphicsState()
    let ambient = NSShadow()
    ambient.shadowColor = NSColor.black.withAlphaComponent(0.24)
    ambient.shadowBlurRadius = 28
    ambient.shadowOffset = NSSize(width: 0, height: -12)
    ambient.set()
    NSColor(calibratedWhite: 0.10, alpha: 1).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [NSColor(calibratedWhite: 0.19, alpha: 1),
                        NSColor(calibratedWhite: 0.09, alpha: 1),
                        NSColor(calibratedWhite: 0.045, alpha: 1)])?.draw(in: tile, angle: -75)

    // Same optical correction as DoppikoCursorMark. AppKit's y axis points
    // upward, so the live mark's -.018 offset becomes +.018 here.
    let markRect = CGRect(x: 208 + 608 * 0.082, y: 208 + 608 * 0.018, width: 608, height: 608)
    let face = cursorPath(.face, in: markRect)
    let fold = cursorPath(.fold, in: markRect)

    // A shallow extrusion is part of the static icon; the live UI uses the
    // two vector faces without a blur or expensive offscreen shadow pass.
    NSGraphicsContext.saveGraphicsState()
    let lift = NSShadow()
    lift.shadowColor = NSColor.black.withAlphaComponent(0.30)
    lift.shadowBlurRadius = 20
    lift.shadowOffset = NSSize(width: 0, height: -11)
    lift.set()
    NSColor(calibratedWhite: 0.54, alpha: 1).setFill()
    face.fill()
    NSGraphicsContext.restoreGraphicsState()

    metal(face, colors: [1, 0.97, 0.89], in: markRect)
    metal(fold, colors: [0.94, 0.87, 0.76], in: markRect)

    NSGraphicsContext.restoreGraphicsState()
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "DoppikoIcon", code: 3)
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
if let preview {
    try fileManager.createDirectory(at: preview.deletingLastPathComponent(), withIntermediateDirectories: true)
    try iconPNG(pixels: 1024).write(to: preview)
}
print("Icon: \(output.path)")
