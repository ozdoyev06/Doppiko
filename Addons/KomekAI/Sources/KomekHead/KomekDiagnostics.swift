import AppKit
import AVFoundation
import Foundation

/// Explicit CLI diagnostics. Synthetic checks never open a camera; the camera
/// check never constructs a cursor driver, records video or saves real pixels.
@MainActor
enum KomekDiagnostics {
    private static var started = false
    private enum Failure: Error { case invalidArguments, image, render }

    static func launchIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        guard let flag = ["--preview-check", "--camera-check"].first(where: arguments.contains) else { return false }
        guard !started else { return true }
        started = true
        guard let index = arguments.firstIndex(of: flag), arguments.count > index + 1,
              !arguments[index + 1].hasPrefix("--") else {
            FileHandle.standardError.write(Data("A diagnostic output directory is required.\n".utf8))
            exit(64)
        }
        let directory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try await Task.sleep(for: .milliseconds(150))
                for window in NSApp.windows { window.orderOut(nil) }
                let passed = flag == "--preview-check"
                    ? try previewCheck(directory: directory)
                    : try await cameraCheck(directory: directory)
                exit(passed ? 0 : 1)
            } catch {
                // Diagnostics never include captured image data in errors.
                try? write(["passed": false, "diagnosticError": true], to: directory.appendingPathComponent("diagnostic-error.json"))
                exit(1)
            }
        }
        return true
    }

    private static func previewCheck(directory: URL) throws -> Bool {
        let image = try syntheticImage()
        let points = [CGPoint(x: 0.24, y: 0.72), CGPoint(x: 0.71, y: 0.33), CGPoint(x: 0.43, y: 0.61)]
        let model = CameraPreviewModel()
        model.update(CameraPreviewFrame(image: image, landmarks: points, faceBounds: nil, faceCount: 1, timestamp: 0))
        let surface = CameraPreviewSurface()
        surface.connect(to: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = surface
        defer { surface.disconnect(); window.close() }
        var results: [[String: Any]] = []
        for (name, size) in [("wide", NSSize(width: 640, height: 400)), ("square", NSSize(width: 450, height: 450))] {
            window.setContentSize(size)
            surface.frame = NSRect(origin: .zero, size: size)
            surface.layoutSubtreeIfNeeded()
            surface.displayIfNeeded()
            guard let bitmap = surface.bitmapImageRepForCachingDisplay(in: surface.bounds) else { throw Failure.render }
            surface.cacheDisplay(in: surface.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure.render }
            try png.write(to: directory.appendingPathComponent("preview-" + name + ".png"), options: .atomic)

            let scale = min(size.width / 400, size.height / 300)
            let rect = CGRect(x: (size.width - 400 * scale) / 2, y: (size.height - 300 * scale) / 2,
                              width: 400 * scale, height: 300 * scale)
            func pixel(_ point: CGPoint) -> (x: Int, y: Int) {
                let x = (rect.minX + point.x * rect.width) * CGFloat(bitmap.pixelsWide) / size.width
                let y = (rect.minY + point.y * rect.height) * CGFloat(bitmap.pixelsHigh) / size.height
                // NSBitmapImageRep scanlines are top-first; the native view is
                // lower-left, so convert only the PROBE, never the rendered UI.
                return (Int(x.rounded()), bitmap.pixelsHigh - 1 - Int(y.rounded()))
            }
            func color(_ point: CGPoint) -> NSColor? {
                let p = pixel(point)
                guard p.x >= 0, p.y >= 0, p.x < bitmap.pixelsWide, p.y < bitmap.pixelsHigh else { return nil }
                return bitmap.colorAt(x: p.x, y: p.y)?.usingColorSpace(.sRGB)
            }
            func white(_ point: CGPoint) -> Bool {
                let p = pixel(point)
                for x in max(0, p.x - 1)...min(bitmap.pixelsWide - 1, p.x + 1) {
                    for y in max(0, p.y - 1)...min(bitmap.pixelsHigh - 1, p.y + 1) {
                        if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                           min(c.redComponent, c.greenComponent, c.blueComponent) > 0.65 { return true }
                    }
                }
                return false
            }
            let red = color(CGPoint(x: 0.1, y: 0.13)), green = color(CGPoint(x: 0.9, y: 0.13))
            let blue = color(CGPoint(x: 0.1, y: 0.87)), amber = color(CGPoint(x: 0.9, y: 0.87))
            let cornerSamples = [("red", CGPoint(x: 0.1, y: 0.13)), ("green", CGPoint(x: 0.9, y: 0.13)),
                                 ("blue", CGPoint(x: 0.1, y: 0.87)), ("amber", CGPoint(x: 0.9, y: 0.87))]
                .map { name, point -> [String: Any] in
                    let p = pixel(point)
                    guard let c = color(point) else { return ["name": name, "x": p.x, "y": p.y, "available": false] }
                    return ["name": name, "x": p.x, "y": p.y, "available": true,
                            "red": c.redComponent, "green": c.greenComponent, "blue": c.blueComponent]
                }
            // This checks spatial orientation, not display color calibration.
            // AppKit's display-backed cache may gamut-map saturated channels
            // (observed green = .164/.939/.304 even from an sRGB source).
            // Require four distinctly identifiable colors with a wide margin.
            let corners = red.map { $0.redComponent > 0.7 && $0.redComponent - max($0.greenComponent, $0.blueComponent) > 0.4 } == true
                && green.map { $0.greenComponent > 0.7 && $0.greenComponent - max($0.redComponent, $0.blueComponent) > 0.4 } == true
                && blue.map { $0.blueComponent > 0.7 && $0.blueComponent - max($0.redComponent, $0.greenComponent) > 0.4 } == true
                && amber.map { $0.redComponent > 0.7 && $0.greenComponent > 0.5 && min($0.redComponent, $0.greenComponent) - $0.blueComponent > 0.3 } == true
            let landmarks = points.allSatisfy(white)
            let noMirroredDots = points.allSatisfy { !white(CGPoint(x: 1 - $0.x, y: $0.y)) }
            let noFlippedDots = points.allSatisfy { !white(CGPoint(x: $0.x, y: 1 - $0.y)) }
            results.append(["name": name, "width": bitmap.pixelsWide, "height": bitmap.pixelsHigh,
                "cornersCorrect": corners, "landmarksAligned": landmarks, "unmirrored": noMirroredDots,
                "notVerticallyFlipped": noFlippedDots,
                "cornerColorSpace": "sRGB", "cornerSamples": cornerSamples,
                "landmarkPixels": points.map { point -> [String: Any] in let p = pixel(point); return ["x": p.x, "y": p.y, "white": white(point)] },
                "passed": corners && landmarks && noMirroredDots && noFlippedDots])
        }
        let passed = results.allSatisfy { $0["passed"] as? Bool == true }
        try write(["passed": passed, "syntheticOnly": true, "cameraStarted": false, "cursorEvents": false,
                   "networkUsed": false, "cases": results], to: directory.appendingPathComponent("preview-check.json"))
        return passed
    }

    private static func cameraCheck(directory: URL) async throws -> Bool {
        let preview = CameraPreviewModel(), camera = CameraTracker(), close = CloseObserver()
        let surface = CameraPreviewSurface()
        surface.connect(to: preview)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Komek.AI — проверка камеры"
        window.isReleasedWhenClosed = false
        window.delegate = close
        window.contentView = surface
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { camera.stop(); preview.clear(); surface.disconnect(); window.close() }
        let permissionReply = PermissionReply()
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in permissionReply.value = granted }
            }
            let deadline = Date().addingTimeInterval(90)
            while permissionReply.value == nil && Date() < deadline && !close.closed {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        let authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        var frames = 0, faceFrames = 0, maxLandmarks = 0, width = 0, height = 0
        var mirrored = false, failed = false
        var firstPreviewAt: Date?
        camera.onPreview = { frame in
            guard !close.closed else { return }
            if firstPreviewAt == nil { firstPreviewAt = Date() }
            preview.update(frame)
            frames += 1
            if frame.faceCount == 1 { faceFrames += 1 }
            maxLandmarks = max(maxLandmarks, frame.landmarks.count)
            width = frame.image.width; height = frame.image.height
            mirrored = mirrored || frame.isMirrored
        }
        camera.onError = { _ in failed = true }
        let began = Date()
        if authorized && !close.closed {
            camera.start()
            // Allow device/first-Vision warmup before measuring the preview.
            // A machine under memory pressure can need longer than ten seconds.
            while !close.closed && !failed {
                if let firstPreviewAt {
                    if Date().timeIntervalSince(firstPreviewAt) >= 10 { break }
                } else if Date().timeIntervalSince(began) >= 30 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        let capture = camera.diagnosticsSnapshot()
        camera.stop()
        preview.clear()
        // Let AVFoundation release the device on its own serial queue.
        try await Task.sleep(for: .milliseconds(200))
        let passed = authorized && frames > 0 && maxLandmarks > 0 && !mirrored && !failed
        try write(["passed": passed, "cameraAuthorized": authorized, "frames": frames, "faceFrames": faceFrames,
                   "maxLandmarks": maxLandmarks, "width": width, "height": height, "mirrored": mirrored,
                   "captureError": failed, "closedByUser": close.closed, "elapsedSeconds": Date().timeIntervalSince(began),
                   "sessionConfigured": capture.configured, "sessionRunning": capture.sessionRunning,
                   "sampleBuffers": capture.sampleBuffers, "analyzedFrames": capture.analyzedFrames, "captureErrorCount": capture.errorCount,
                   "cameraStopRequested": true, "realFramesSaved": false, "cursorEvents": false, "networkUsed": false],
                  to: directory.appendingPathComponent("camera-check.json"))
        return passed
    }

    private static func syntheticImage() throws -> CGImage {
        // DeviceRGB is display-dependent: on the QA display its nominal blue
        // converts to sRGB green=0.353. Specify source AND probe color spaces
        // instead of weakening the fixed primary-color thresholds below.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 400 * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure.image }
        func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGColor {
            CGColor(colorSpace: space, components: [red, green, blue, 1])!
        }
        context.setFillColor(rgb(0.07, 0.07, 0.07))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        for (rect, color) in [(CGRect(x: 20, y: 20, width: 40, height: 40), rgb(0.95, 0.1, 0.1)),
            (CGRect(x: 340, y: 20, width: 40, height: 40), rgb(0.1, 0.95, 0.1)),
            (CGRect(x: 20, y: 240, width: 40, height: 40), rgb(0.1, 0.1, 0.95)),
            (CGRect(x: 340, y: 240, width: 40, height: 40), rgb(0.95, 0.7, 0.1))] {
            context.setFillColor(color); context.fill(rect)
        }
        context.setFillColor(rgb(1, 1, 1))
        context.fill(CGRect(x: 150, y: 140, width: 48, height: 6))
        context.fill(CGRect(x: 150, y: 140, width: 6, height: 35))
        guard let image = context.makeImage() else { throw Failure.image }
        return image
    }

    private static func write(_ result: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private final class CloseObserver: NSObject, NSWindowDelegate {
        var closed = false
        func windowWillClose(_ notification: Notification) { closed = true }
    }

    @MainActor
    private final class PermissionReply {
        var value: Bool?
    }
}
