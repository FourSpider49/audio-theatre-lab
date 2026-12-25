import AVFoundation

/// The latest un-filtered reading, used by the calibration.
struct RawHeadSample {
    var yaw = 0.0               // degrees, turn right = positive
    var vertical = 0.0          // nose height below the eye line (eye-distance units)
    var time = 0.0              // system uptime when it was measured
    var hasFace = false
}

/// Camera -> Vision -> yaw filter. Exposes `headYawDegrees()` (turn right = positive) for the
/// control loop and a snapshot of the wireframe for the UI window.
/// The camera only runs between start() and stop(); the app starts it for Spatial mode and for calibration only.
final class HeadTracker: @unchecked Sendable {
    let capture = CameraCapture()

    private let estimator = FaceYawEstimator()
    private let filter = HeadYawFilter()
    private let snapshot = Locked(TrackingSnapshot())
    private let centerOffset = Locked(0.0)
    private let inverted = Locked(false)
    private let lastFaceSeen = Locked(0.0)
    private let running = Locked(false)
    private let rawSampleBox = Locked(RawHeadSample())
    private let profile = Locked<HeadCalibrationProfile?>(nil)
    private let log = DiagnosticsLogger.shared

    init() {
        capture.onFrame = { [weak self] buffer, stamp in self?.handle(buffer, stamp) }
    }

    // MARK: Control

    func start() {
        guard !running.value else { return }
        running.value = true
        filter.reset()
        lastFaceSeen.value = 0
        capture.start()
    }

    func stop() {
        guard running.value else { return }
        running.value = false
        capture.stop()
        var s = snapshot.value
        s.hasFace = false
        snapshot.value = s
    }

    func recenter() {
        centerOffset.value = filter.smoothedDegrees
        log.event("CAM", "recentered at \(String(format: "%.1f", centerOffset.value))°")
    }

    /// Use what the calibration learned: its straight-ahead direction, per-side limits and dead zone.
    func applyCalibration(_ p: HeadCalibrationProfile?) {
        profile.value = p
        if let p {
            centerOffset.value = p.centerYawDegrees
            log.event("CAM", "calibration applied: \(p.summary)")
        }
    }

    func rawSample() -> RawHeadSample { rawSampleBox.value }
    func smoothedYawDegrees() -> Double { filter.smoothedDegrees }

    func setInverted(_ value: Bool) {
        inverted.value = value
        log.event("CAM", "invert direction = \(value)")
    }

    // MARK: Output

    /// Head yaw in degrees, turn RIGHT = positive, predicted ahead to hide latency.
    /// Eases back to 0 when the face is lost.
    func headYawDegrees() -> Double {
        let now = ProcessInfo.processInfo.systemUptime
        var yaw = filter.predictedDegrees(at: now) - centerOffset.value
        let lost = now - lastFaceSeen.value
        if lost > 0.5 { yaw *= max(0, 1 - (lost - 0.5) / 1.5) }
        // Dead zone from the calibration (a small default before one exists): tiny movements do nothing.
        if let p = profile.value {
            yaw = p.apply(toYaw: yaw)
        } else if abs(yaw) <= 1.5 {
            yaw = 0
        }
        if inverted.value { yaw = -yaw }
        return max(-90, min(90, yaw))
    }

    func currentSnapshot() -> TrackingSnapshot { snapshot.value }

    // MARK: Frames (capture queue)

    private func handle(_ buffer: CVPixelBuffer, _ stamp: TimeInterval) {
        let t0 = ProcessInfo.processInfo.systemUptime
        let result = estimator.process(buffer)
        let t1 = ProcessInfo.processInfo.systemUptime

        log.sample("CAM.vision_ms", (t1 - t0) * 1000)
        log.sample("CAM.latency_ms", (t1 - stamp) * 1000)       // capture -> result

        var snap = TrackingSnapshot()
        snap.imageAspect = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(CVPixelBufferGetHeight(buffer))

        if let r = result {
            snap.hasFace = true
            snap.polylines = r.polylines
            snap.pupils = r.pupils
            snap.faceBox = r.faceBox
            if let yaw = r.yawRatioDegrees {
                if t1 - lastFaceSeen.value > 1.0 { filter.reset() }     // face just re-acquired
                let age = t1 - stamp
                filter.update(rawDegrees: yaw, timestamp: (age >= 0 && age < 1.0) ? stamp : t1)
                lastFaceSeen.value = t1
                rawSampleBox.value = RawHeadSample(yaw: yaw, vertical: r.verticalRatio ?? 0, time: t1, hasFace: true)
                log.gauge("CAM.yaw_ratio", yaw)
                if let v = r.yawVisionDegrees { log.gauge("CAM.yaw_vision", v) }
            }
        }
        if result == nil {
            var last = rawSampleBox.value
            last.hasFace = false
            rawSampleBox.value = last
        }
        log.gauge("CAM.face", result == nil ? 0 : 1)
        snapshot.value = snap
    }
}
