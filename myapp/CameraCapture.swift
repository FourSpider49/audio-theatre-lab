import AVFoundation
import UIKit

/// Front camera -> upright, mirrored BGRA frames on a private queue, plus a preview layer.
/// Frames that arrive while Vision is still busy are dropped (alwaysDiscardsLateVideoFrames).
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let previewLayer: AVCaptureVideoPreviewLayer

    /// Called on the capture queue: (pixel buffer, capture timestamp in host-clock seconds).
    var onFrame: ((CVPixelBuffer, TimeInterval) -> Void)?

    private let queue = DispatchQueue(label: "camera.capture", qos: .userInitiated)
    private let output = AVCaptureVideoDataOutput()
    private let captureAngle = Locked<CGFloat>(0)
    private var configured = false
    private var device: AVCaptureDevice?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationTimer: Timer?
    private let log = DiagnosticsLogger.shared

    override init() {
        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.videoGravity = .resizeAspect
        super.init()
    }

    // MARK: Start / stop

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted { self?.run() }
                else { self?.log.event("CAM", "ERROR camera permission denied") }
            }
        default:
            log.event("CAM", "ERROR camera access is off. Add the Camera capability (with a usage description) in the app settings.")
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning {
                session.stopRunning()
                log.event("CAM", "camera stopped")
            }
        }
        DispatchQueue.main.async { [self] in
            rotationTimer?.invalidate()
            rotationTimer = nil
        }
    }

    private func run() {
        queue.async { [self] in
            configureIfNeeded()
            guard configured else { return }
            if !session.isRunning {
                session.startRunning()
                log.event("CAM", "camera started")
            }
            DispatchQueue.main.async { self.startRotationTimer() }
        }
    }

    // MARK: Configuration (capture queue)

    private func configureIfNeeded() {
        guard !configured else { return }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera],
            mediaType: .video, position: .front)
        guard let cam = discovery.devices.first else {
            log.event("CAM", "ERROR no front camera found")
            return
        }

        session.beginConfiguration()
        // We only capture video. By default a capture session reconfigures the app's AVAudioSession, which was
        // leaving the music engine silent after the Spatial test.
        session.automaticallyConfiguresApplicationAudioSession = false
        session.usesApplicationAudioSession = false
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }

        guard let input = try? AVCaptureDeviceInput(device: cam), session.canAddInput(input) else {
            session.commitConfiguration()
            log.event("CAM", "ERROR cannot add camera input")
            return
        }
        session.addInput(input)

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            log.event("CAM", "ERROR cannot add video output")
            return
        }
        session.addOutput(output)

        // Mirror like a selfie so "turn head right" = nose moves right in the image.
        if let c = output.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = true
        }
        session.commitConfiguration()

        do {
            try cam.lockForConfiguration()
            cam.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            cam.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            cam.unlockForConfiguration()
        } catch {
            log.event("CAM", "WARN could not lock 30 fps: \(error)")
        }

        device = cam
        configured = true
        log.event("CAM", "using \(cam.localizedName) (\(cam.deviceType.rawValue))")
    }

    // MARK: Rotation (main queue) – keeps frames upright when the iPad rotates

    private func startRotationTimer() {
        guard let cam = device else { return }
        if rotation == nil {
            rotation = AVCaptureDevice.RotationCoordinator(device: cam, previewLayer: previewLayer)
        }
        rotationTimer?.invalidate()
        rotationTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.syncRotation()
        }
        syncRotation()
    }

    private func syncRotation() {
        guard let coordinator = rotation else { return }
        captureAngle.value = coordinator.videoRotationAngleForHorizonLevelCapture
        let previewAngle = coordinator.videoRotationAngleForHorizonLevelPreview
        if let c = previewLayer.connection, c.isVideoRotationAngleSupported(previewAngle) {
            c.videoRotationAngle = previewAngle
        }
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let angle = captureAngle.value
        if connection.isVideoRotationAngleSupported(angle), connection.videoRotationAngle != angle {
            connection.videoRotationAngle = angle
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        log.count("CAM.frames")
        onFrame?(pixelBuffer, CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)))
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        log.count("CAM.dropped")
    }
}
