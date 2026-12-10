import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO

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

    static func capture(session: AVCaptureSession? = nil, queue: DispatchQueue? = nil, enhance: Bool = false) async throws -> Data {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            guard await AVCaptureDevice.requestAccess(for: .video) else { throw Failure.permission }
        } else if status != .authorized { throw Failure.permission }
        try Task.checkCancellation()
        let worker = Worker(session: session, queue: queue, enhance: enhance)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { worker.start($0) }
        } onCancel: {
            worker.cancel()
        }
    }

    private final class Worker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        private let queue: DispatchQueue
        private let session: AVCaptureSession
        private let ownsSession: Bool
        private let enhance: Bool
        private var output: AVCaptureVideoDataOutput?

        init(session: AVCaptureSession?, queue: DispatchQueue?, enhance: Bool) {
            ownsSession = session == nil
            self.session = session ?? AVCaptureSession()
            self.queue = queue ?? DispatchQueue(label: "app.doppiko.camera.snapshot")
            self.enhance = enhance
        }
        private var continuation: CheckedContinuation<Data, Error>?
        private var cancelled = false
        private var earliestFrame = DispatchTime.now()

        func start(_ continuation: CheckedContinuation<Data, Error>) {
            queue.async {
                guard !self.cancelled else { continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                do {
                    if self.ownsSession {
                        guard let camera = AVCaptureDevice.default(for: .video) else { throw Failure.unavailable }
                        let source = try AVCaptureDeviceInput(device: camera)
                        guard self.session.canAddInput(source) else { throw Failure.unavailable }
                        self.session.addInput(source)
                        let preset: AVCaptureSession.Preset = self.enhance ? .hd1280x720 : .vga640x480
                        if self.session.canSetSessionPreset(preset) { self.session.sessionPreset = preset }
                    } else if !self.session.isRunning { throw Failure.unavailable }
                    let output = AVCaptureVideoDataOutput()
                    output.alwaysDiscardsLateVideoFrames = true
                    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                    guard self.session.canAddOutput(output) else { throw Failure.unavailable }
                    self.output = output
                    self.session.addOutput(output)
                    output.setSampleBufferDelegate(self, queue: self.queue)
                    if self.ownsSession { self.session.startRunning() }
                    self.earliestFrame = .now() + .milliseconds(self.ownsSession ? 350 : 0)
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
            let prepared = enhance ? CameraImageEnhancement.prepare(image, colorSpace: space) : image
            guard let jpeg = CameraImageEnhancement.context.jpegRepresentation(
                of: prepared, colorSpace: space, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.9]) else { return }
            finish(.success(jpeg))
        }

        private func finish(_ result: Result<Data, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            if let output {
                output.setSampleBufferDelegate(nil, queue: nil)
                session.removeOutput(output)
                self.output = nil
            }
            if ownsSession, session.isRunning { session.stopRunning() }
            continuation.resume(with: result)
        }
    }
}

enum CameraImageEnhancement {
    static let context = CIContext(options: [.cacheIntermediates: false])

    static func prepare(_ image: CIImage, colorSpace: CGColorSpace) -> CIImage {
        let longSide = max(image.extent.width, image.extent.height)
        let scale = min(1, 1440 / max(1, longSide))
        let resized = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let average = CIFilter.areaAverage()
        average.inputImage = resized
        average.extent = resized.extent
        guard let sample = average.outputImage else { return resized }
        var rgb = [UInt8](repeating: 0, count: 4)
        rgb.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            context.render(sample, toBitmap: base, rowBytes: 4, bounds: sample.extent,
                           format: .RGBA8, colorSpace: colorSpace)
        }
        let brightness = (0.2126 * Double(rgb[0]) + 0.7152 * Double(rgb[1]) + 0.0722 * Double(rgb[2])) / 255
        guard brightness < 0.40 else { return resized }

        // Lift shadows more than highlights. Bound gain so very dark frames do
        // not amplify noise indefinitely or lose the light parts of the scene.
        let strength = min(1, max(0, (0.40 - brightness) / 0.32))
        let noise = CIFilter.noiseReduction()
        noise.inputImage = resized
        noise.noiseLevel = Float(0.012 * strength)
        noise.sharpness = 0.45
        let shadows = CIFilter.highlightShadowAdjust()
        shadows.inputImage = noise.outputImage ?? resized
        shadows.shadowAmount = Float(strength * 0.65)
        shadows.highlightAmount = 1
        let gamma = CIFilter.gammaAdjust()
        gamma.inputImage = shadows.outputImage ?? resized
        gamma.power = Float(1 - strength * 0.42)
        return (gamma.outputImage ?? resized).cropped(to: resized.extent)
    }
}
