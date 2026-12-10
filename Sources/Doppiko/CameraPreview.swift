import AppKit
import AVFoundation

/// Local preview. The session runs on its own serial queue and sends no frames.
@MainActor
final class CameraPreview: NSObject, NSWindowDelegate {
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "app.doppiko.camera.preview")
    private var panel: NSPanel?

    var isOpen: Bool { panel != nil }

    func open() async throws {
        guard !isOpen else { return }
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        if authorization == .notDetermined {
            guard await AVCaptureDevice.requestAccess(for: .video) else { throw CameraFrameCapture.Failure.permission }
        } else if authorization != .authorized { throw CameraFrameCapture.Failure.permission }
        try Task.checkCancellation()
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 390),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Doppiko · Camera"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let view = NSView(frame: window.contentView?.bounds ?? .zero)
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspect
        view.wantsLayer = true
        view.layer = preview
        window.contentView = view
        let session = self.session
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    if session.inputs.isEmpty {
                        guard let camera = AVCaptureDevice.default(for: .video) else { throw CameraFrameCapture.Failure.unavailable }
                        let input = try AVCaptureDeviceInput(device: camera)
                        guard session.canAddInput(input) else { throw CameraFrameCapture.Failure.unavailable }
                        session.addInput(input)
                        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                    }
                    session.startRunning()
                    guard session.isRunning else { throw CameraFrameCapture.Failure.noFrame }
                    result.resume()
                } catch { result.resume(throwing: error) }
            }
        }
        if Task.isCancelled {
            await stopSession()
            throw CancellationError()
        }
        panel = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func captureForAnalysis() async throws -> Data {
        guard isOpen else { throw CameraFrameCapture.Failure.unavailable }
        return try await CameraFrameCapture.capture(session: session, queue: sessionQueue, enhance: true)
    }

    func close() async {
        panel?.delegate = nil
        panel?.close()
        panel = nil
        await stopSession()
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        let session = self.session
        sessionQueue.async { if session.isRunning { session.stopRunning() } }
    }

    private func stopSession() async {
        let session = self.session
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                if session.isRunning { session.stopRunning() }
                continuation.resume()
            }
        }
    }
}
