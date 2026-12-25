import Foundation

/// The ONLY code that moves sources. Runs at ~90 Hz on its own queue (never the render thread).
final class ControlLoop: @unchecked Sendable {
    private let engine: SpatialEngine
    private let provider: Locked<any PoseProvider>
    private let rateHz: Double
    private let queue = DispatchQueue(label: "control.loop", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var lastTick: UInt64 = 0
    private var lastAzimuth: Double?
    private let log = DiagnosticsLogger.shared

    init(engine: SpatialEngine, provider: any PoseProvider, rateHz: Double = 90) {
        self.engine = engine
        self.provider = Locked(provider)
        self.rateHz = rateHz
    }

    func setProvider(_ p: any PoseProvider) { provider.value = p }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .nanoseconds(Int(1e9 / rateHz)), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
            log.event("CTRL", "loop started @\(Int(rateHz)) Hz")
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            lastTick = 0
            lastAzimuth = nil
            log.event("CTRL", "loop stopped")
        }
    }

    private func tick() {
        let now = DispatchTime.now().uptimeNanoseconds
        if lastTick != 0 { log.sample("CTRL.tick_ms", Double(now - lastTick) / 1e6) }
        lastTick = now

        let time = engine.currentTrackTime()
        let pose = provider.value.pose(trackTime: time, preset: engine.currentPreset)
        engine.apply(pose)

        // Smoothness metric: angular step of the left source between ticks (degrees).
        let az = atan2(Double(pose.left.x), Double(-pose.left.z)) * 180.0 / Double.pi
        let azR = atan2(Double(pose.right.x), Double(-pose.right.z)) * 180.0 / Double.pi
        log.gauge("POSE.track_s", time)
        log.gauge("POSE.left_az_deg", az)
        log.gauge("POSE.right_az_deg", azR)
        log.gauge("POSE.listener_yaw_deg", Double(pose.listenerYawDegrees))
        if let last = lastAzimuth {
            var d = az - last
            if d > 180 { d -= 360 } else if d < -180 { d += 360 }
            log.sample("POSE.step_deg", abs(d))
        }
        lastAzimuth = az
    }
}
