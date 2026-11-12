import AVFoundation
import Combine
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Vision

/// RAM-only pixels and landmarks from the SAME, unmirrored, orientation-up frame.
/// Coordinates are normalized to the whole image, with a lower-left origin.
struct CameraPreviewFrame {
    let image: CGImage
    let landmarks: [CGPoint]
    let faceBounds: CGRect?
    let faceCount: Int
    let timestamp: TimeInterval
    let isMirrored: Bool = false
}

/// Numeric, RAM-only pipeline health. Contains no camera pixels or face data.
struct CameraTrackerDiagnostics {
    var configured = false
    var sessionRunning = false
    var sampleBuffers = 0
    var analyzedFrames = 0
    var errorCount = 0
}

/// Observed by the native preview alone, not by the entire settings view.
@MainActor
final class CameraPreviewModel: ObservableObject {
    @Published private(set) var frame: CameraPreviewFrame?

    func update(_ frame: CameraPreviewFrame) { self.frame = frame }
    func clear() { if frame != nil { frame = nil } }
}

// Capture/inference remain local. There is no recording, disk cache or network.
final class CameraTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Detection {
        case pose(FacePose)
        case noFace
        case multipleFaces
    }

    var onDetection: (@MainActor (Detection, TimeInterval) -> Void)?
    var onPreview: (@MainActor (CameraPreviewFrame) -> Void)?
    var onError: (@MainActor (String) -> Void)?

    private let session = AVCaptureSession()
    private let cameraQueue = DispatchQueue(label: "ai.komek.camera.session", qos: .userInitiated)
    private let framesQueue = DispatchQueue(label: "ai.komek.camera.vision", qos: .userInitiated)
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private let stateLock = NSLock()
    private var diagnostics = CameraTrackerDiagnostics()
    private var activeGeneration: UUID?
    private var pendingPreviewGeneration: UUID?
    private var pendingDetection: (generation: UUID, value: Detection, time: TimeInterval)?
    // The following three properties are confined to framesQueue.
    private var processingGeneration: UUID?
    private var lastFrame: TimeInterval = 0
    private var lastPreview: TimeInterval = 0
    private var configured = false // cameraQueue only
    private var observers = [NSObjectProtocol]()

    /// Does not query AVFoundation or wait for its capture/inference queues.
    func diagnosticsSnapshot() -> CameraTrackerDiagnostics {
        stateLock.lock()
        defer { stateLock.unlock() }
        return diagnostics
    }

    override init() {
        super.init()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] notification in
            guard let self, let generation = self.currentGeneration() else { return }
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self.sendError("Камера остановлена: \(error?.localizedDescription ?? "ошибка устройства")", generation: generation)
        })
        observers.append(center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: nil) { [weak self] _ in
            guard let self, let generation = self.currentGeneration() else { return }
            self.sendError("Камера временно недоступна. Проверьте подключение и запустите снова", generation: generation)
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        let captureSession = session
        cameraQueue.async { if captureSession.isRunning { captureSession.stopRunning() } }
    }

    /// Called only after explicit Start and permission checks in HeadEngine.
    func start() {
        let generation = UUID()
        stateLock.lock()
        activeGeneration = generation
        diagnostics.sampleBuffers = 0
        diagnostics.analyzedFrames = 0
        diagnostics.errorCount = 0
        stateLock.unlock()
        cameraQueue.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            if !self.configured {
                do { try self.configureSession() }
                catch {
                    self.sendError("Не удалось открыть камеру: \(error.localizedDescription)", generation: generation)
                    return
                }
            }
            self.updateSessionDiagnostics()
            guard self.isCurrent(generation) else { return }
            // This barrier follows all callbacks from the stopped session.
            self.framesQueue.async { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                self.processingGeneration = generation
                self.lastFrame = 0
                self.lastPreview = 0
            }
            if !self.session.isRunning { self.session.startRunning() }
            self.updateSessionDiagnostics()
        }
    }

    func stop() {
        // Invalidate synchronously: queued frames cannot publish after Stop.
        stateLock.lock()
        activeGeneration = nil
        stateLock.unlock()
        cameraQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
            self.updateSessionDiagnostics()
        }
    }

    private func configureSession() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .medium
        guard let device = AVCaptureDevice.default(for: .video) else { throw CameraFailure.notFound }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CameraFailure.cannotConnect }
        session.addInput(input)
        let video = AVCaptureVideoDataOutput()
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(self, queue: framesQueue)
        guard session.canAddOutput(video) else {
            session.removeInput(input)
            throw CameraFailure.cannotConnect
        }
        session.addOutput(video)
        if let connection = video.connection(with: .video) {
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            // Do not independently rotate the preview or the Vision image.
            if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
        }
        configured = true
    }

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        stateLock.lock()
        if activeGeneration != nil { diagnostics.sampleBuffers += 1 }
        stateLock.unlock()
        guard let generation = processingGeneration, isCurrent(generation),
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Camera rates can jitter; a little tolerance avoids halving a 30Hz feed.
        if now - lastFrame < 1.0 / 32.0 { return }
        lastFrame = now
        autoreleasepool {
            let request = VNDetectFaceLandmarksRequest()
            do {
                // Same raw RGB pixels, same orientation for analysis and drawing.
                let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
                try handler.perform([request])
                stateLock.lock()
                if activeGeneration == generation { diagnostics.analyzedFrames += 1 }
                stateLock.unlock()
                let faces = (request.results ?? []).filter {
                    $0.boundingBox.width * $0.boundingBox.height > 0.025 && $0.confidence > 0.3
                }
                if faces.count == 1, let face = faces.first {
                    let box = face.boundingBox
                    let nosePoints = face.landmarks?.nose?.normalizedPoints ?? []
                    let noseY = nosePoints.isEmpty ? 0.5 : nosePoints.map(\.y).reduce(0, +) / CGFloat(nosePoints.count)
                    // Match horizontal control to the same raw camera image.
                    // Missing landmarks pause input instead of switching axes.
                    if let yaw = FaceImageGeometry.horizontalSignal(nosePoints) {
                        let pitch = face.pitch.map { FaceImageGeometry.imagePitch(visionPitch: $0.doubleValue) }
                            ?? (Double(noseY) - 0.5) * 1.4
                        let pose = FacePose(centerX: Double(box.midX), centerY: Double(box.midY),
                                            yaw: yaw, pitch: pitch, area: Double(box.width * box.height))
                        sendDetection(.pose(pose), at: now, generation: generation)
                    } else { sendDetection(.noFace, at: now, generation: generation) }
                } else {
                    sendDetection(faces.count > 1 ? .multipleFaces : .noFace, at: now, generation: generation)
                }
                if now - lastPreview >= 1.0 / 16.0, beginPreviewDelivery(generation) {
                    lastPreview = now
                    let image = CIImage(cvPixelBuffer: buffer)
                    if let cgImage = imageContext.createCGImage(image, from: image.extent) {
                        let points = faces.flatMap { face in
                            (face.landmarks?.allPoints?.normalizedPoints ?? []).compactMap {
                                FaceImageGeometry.landmark($0, in: face.boundingBox)
                            }
                        }
                        let frame = CameraPreviewFrame(image: cgImage, landmarks: points,
                                                       faceBounds: faces.count == 1 ? faces.first?.boundingBox : nil,
                                                       faceCount: faces.count, timestamp: now)
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            self.finishPreviewDelivery(generation)
                            guard self.isCurrent(generation) else { return }
                            self.onPreview?(frame)
                        }
                    } else {
                        finishPreviewDelivery(generation)
                    }
                }
            } catch {
                sendError("Ошибка анализа изображения: \(error.localizedDescription)", generation: generation)
            }
        }
    }

    private func currentGeneration() -> UUID? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeGeneration
    }

    /// cameraQueue only: mirror lifecycle state under the diagnostics lock.
    private func updateSessionDiagnostics() {
        let running = session.isRunning
        stateLock.lock()
        diagnostics.configured = configured
        diagnostics.sessionRunning = running
        stateLock.unlock()
    }

    private func isCurrent(_ generation: UUID) -> Bool { currentGeneration() == generation }

    // At most one pending preview image per run. A busy main thread drops
    // frames instead of retaining a growing queue of camera pixels in memory.
    private func beginPreviewDelivery(_ generation: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeGeneration == generation, pendingPreviewGeneration != generation else { return false }
        pendingPreviewGeneration = generation
        return true
    }

    private func finishPreviewDelivery(_ generation: UUID) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if pendingPreviewGeneration == generation { pendingPreviewGeneration = nil }
    }

    private func sendDetection(_ detection: Detection, at time: TimeInterval, generation: UUID) {
        stateLock.lock()
        guard activeGeneration == generation else { stateLock.unlock(); return }
        let needsDelivery = pendingDetection?.generation != generation
        pendingDetection = (generation, detection, time)
        stateLock.unlock()
        guard needsDelivery else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let latest = self.pendingDetection
            if latest?.generation == generation { self.pendingDetection = nil }
            let current = self.activeGeneration == generation
            self.stateLock.unlock()
            guard current, let latest, latest.generation == generation else { return }
            self.onDetection?(latest.value, latest.time)
        }
    }

    private func sendError(_ reason: String, generation: UUID) {
        stateLock.lock()
        if activeGeneration == generation { diagnostics.errorCount += 1 }
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.onError?(reason)
        }
    }

    private enum CameraFailure: LocalizedError {
        case notFound, cannotConnect
        var errorDescription: String? {
            switch self {
            case .notFound: return "Камера не найдена"
            case .cannotConnect: return "Камера занята другим приложением или недоступна"
            }
        }
    }
}
