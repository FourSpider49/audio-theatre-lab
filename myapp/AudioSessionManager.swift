import AVFoundation

/// Owns the AVAudioSession: category, preferred rate/buffer, interruptions, route changes.
final class AudioSessionManager {
    var onInterruptionBegan: (() -> Void)?
    var onInterruptionEnded: ((_ shouldResume: Bool) -> Void)?
    var onOutputLost: (() -> Void)?          // earbuds disconnected etc.

    private(set) var sampleRate: Double = 48_000
    private var observers: [NSObjectProtocol] = []
    private let log = DiagnosticsLogger.shared

    func configure(preferredBufferSeconds: Double = 0.020) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(preferredBufferSeconds)
        try session.setActive(true)
        sampleRate = session.sampleRate
        report("session active")
        if observers.isEmpty { observe() }
    }

    private func report(_ prefix: String) {
        let s = AVAudioSession.sharedInstance()
        let route = s.currentRoute.outputs
            .map { "\($0.portName) (\($0.portType.rawValue))" }
            .joined(separator: ", ")
        log.event("AUDIO", "\(prefix): sr=\(Int(s.sampleRate))Hz "
            + "io_buffer=\(String(format: "%.1f", s.ioBufferDuration * 1000))ms "
            + "out_latency=\(String(format: "%.1f", s.outputLatency * 1000))ms route=[\(route)]")
        if s.currentRoute.outputs.contains(where: { $0.portType == .builtInSpeaker }) {
            log.event("AUDIO", "WARN output is the built-in speaker; 8D needs headphones")
        }
    }

    private func observe() {
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.log.event("AUDIO", "interruption began")
                self.onInterruptionBegan?()
            case .ended:
                let optRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let resume = AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume)
                self.log.event("AUDIO", "interruption ended (shouldResume=\(resume))")
                self.onInterruptionEnded?(resume)
            @unknown default: break
            }
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            self.report("route change (reason=\(reason.rawValue))")
            if reason == .oldDeviceUnavailable { self.onOutputLost?() }
        })
    }
}
