import AVFoundation
import CoreImage
import Foundation

enum CameraFrameCapture {
    enum Failure: LocalizedError {
        case permission, unavailable, noFrame
        var errorDescription: String? {
            switch self {
            case .permission: return "Camera permission is off in macOS Privacy & Security."
            case .unavailable: return "No usable camera is connected."
            case .noFrame: return "The camera did not deliver a frame."
            }
        }
    }

    static func capture() async throws -> Data {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            guard await AVCaptureDevice.requestAccess(for: .video) else { throw Failure.permission }
        } else if status != .authorized { throw Failure.permission }
        try Task.checkCancellation()
        let worker = Worker()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { worker.start($0) }
        } onCancel: {
            worker.cancel()
        }
    }

    private final class Worker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        private let queue = DispatchQueue(label: "app.doppiko.camera.snapshot")
        private let session = AVCaptureSession()
        private var continuation: CheckedContinuation<Data, Error>?
        private var cancelled = false
        private var earliestFrame = DispatchTime.now()

        func start(_ continuation: CheckedContinuation<Data, Error>) {
            queue.async {
                guard !self.cancelled else { continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                do {
                    guard let camera = AVCaptureDevice.default(for: .video) else { throw Failure.unavailable }
                    let source = try AVCaptureDeviceInput(device: camera)
                    let output = AVCaptureVideoDataOutput()
                    output.alwaysDiscardsLateVideoFrames = true
                    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                    guard self.session.canAddInput(source), self.session.canAddOutput(output) else { throw Failure.unavailable }
                    self.session.addInput(source)
                    self.session.addOutput(output)
                    if self.session.canSetSessionPreset(.vga640x480) { self.session.sessionPreset = .vga640x480 }
                    output.setSampleBufferDelegate(self, queue: self.queue)
                    self.session.startRunning()
                    self.earliestFrame = .now() + .milliseconds(450)
                    self.queue.asyncAfter(deadline: .now() + .seconds(4)) { self.finish(.failure(Failure.noFrame)) }
                } catch { self.finish(.failure(error)) }
            }
        }

        func cancel() {
            queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard continuation != nil, DispatchTime.now() >= earliestFrame,
                  let pixels = CMSampleBufferGetImageBuffer(sampleBuffer),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
            let image = CIImage(cvPixelBuffer: pixels)
            guard let jpeg = CIContext().jpegRepresentation(of: image, colorSpace: space) else { return }
            finish(.success(jpeg))
        }

        private func finish(_ result: Result<Data, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            if session.isRunning { session.stopRunning() }
            continuation.resume(with: result)
        }
    }
}
