import AVFoundation
import AudioToolbox

/// Core audio engine: session + AVAudioEngine + AVAudioEnvironmentNode (binaural HRTF) + limiter.
///
/// Graph:  [mono AVAudioPlayerNode sources] -> AVAudioEnvironmentNode -> peak limiter -> main mixer -> output
///
/// Threading: every change to graph topology / engine state runs on ONE serial queue.
/// Per-source properties (position, volume, ...) and the listener orientation are thread-safe in
/// AVAudio3DMixing and may be set from any thread. Nothing here touches the render thread.
final class RearArcEngine: @unchecked Sendable {

    enum State: Equatable { case idle, prepared, running, interrupted }

    /// Rendering algorithm applied to every source (changed via setRenderingAlgorithm).
    private(set) var renderingAlgorithm: AVAudio3DMixingRenderingAlgorithm

    /// Set before prepare(). All three are called on the main queue.
    /// - onEngineRestarted: engine restarted after a route/format change or an interruption.
    ///   CoreAudio stops the players in that case, so the owner must reschedule its sources.
    /// - onInterrupted: a call/Siri interruption began (engine paused by the system).
    /// - onRouteLost: headphones were unplugged (the engine was stopped first).
    var onEngineRestarted: (() -> Void)?
    var onInterrupted: (() -> Void)?
    var onRouteLost: (() -> Void)?

    private let referenceDistance: Float
    private let rolloffFactor: Float
    private let useLimiter: Bool
    private let useEnvironment: Bool
    private let queue = DispatchQueue(label: "reararc.engine", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let environment = AVAudioEnvironmentNode()
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0, componentFlagsMask: 0))
    private var sources: [AVAudioPlayerNode] = []
    private var state: State = .idle
    private var graphSampleRate = 48_000.0
    private var observers: [NSObjectProtocol] = []

    /// - Parameter referenceDistance: distance (m) inside which sources are not attenuated.
    ///   Use a value larger than any orbit radius for constant loudness; 1 gives the natural 1/d falloff.
    /// - Parameter rolloffFactor: how fast level drops beyond referenceDistance (1 = natural 1/d law).
    /// - Parameter useLimiter: optional peak limiter after the environment node (off by default so the
    ///   graph is exactly environment -> main mixer while we verify the spatialisation).
    init(renderingAlgorithm: AVAudio3DMixingRenderingAlgorithm = .HRTF,
         referenceDistance: Float = 1, rolloffFactor: Float = 1, useLimiter: Bool = false,
         useEnvironment: Bool = true) {
        self.useEnvironment = useEnvironment
        self.renderingAlgorithm = renderingAlgorithm
        self.referenceDistance = referenceDistance
        self.rolloffFactor = rolloffFactor
        self.useLimiter = useLimiter
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        engine.stop()
    }

    // MARK: - Public API (thread-safe; do not call from inside the engine queue)

    var currentState: State { queue.sync { state } }
    var sampleRate: Double { queue.sync { graphSampleRate } }

    /// Idempotent. Configures the session, builds the graph and the environment. Does not start audio.
    func prepare() throws { try queue.sync { try prepareLocked() } }

    /// Idempotent. Starts the engine.
    func start() throws { try queue.sync { try startLocked() } }

    func stop() { queue.sync { stopLocked() } }

    /// Self-heal: re-activates the session and restarts the engine if something (another engine, the camera,
    /// a route change) left it stopped. Safe to call at any time; does nothing when everything is fine.
    func ensureRunning() throws { try queue.sync { try ensureRunningLocked() } }

    /// Creates a MONO source feeding the environment node. (Only mono inputs are spatialised.)
    func makeSource() throws -> AVAudioPlayerNode { try queue.sync { try makeSourceLocked() } }

    /// Diagnostic only: a STEREO player wired straight to the main mixer, bypassing the environment node.
    func makeBypassSource() throws -> AVAudioPlayerNode { try queue.sync { try makeBypassSourceLocked() } }

    /// Diagnostic / custom DSP: attaches any node (e.g. an AVAudioSourceNode) straight to the main mixer,
    /// bypassing the environment node.
    func connectDirect(_ node: AVAudioNode) throws { try queue.sync { try connectDirectLocked(node) } }

    /// Own-DSP path: attaches `node` -> reverb -> main mixer (all plain stereo). Returns the reverb unit
    /// (wetDryMix starts at 0; the caller controls it).
    func connectDirectWithReverb(_ node: AVAudioNode) throws -> AVAudioUnitReverb {
        try queue.sync { try connectDirectWithReverbLocked(node) }
    }

    /// Listener head rotation in degrees (positive = counter-clockwise seen from above).
    /// Safe to call at control rate from any thread.
    func setListenerYaw(_ degrees: Float) {
        environment.listenerAngularOrientation = AVAudio3DAngularOrientation(yaw: degrees, pitch: 0, roll: 0)
    }

    func setRenderingAlgorithm(_ algorithm: AVAudio3DMixingRenderingAlgorithm) {
        queue.sync {
            renderingAlgorithm = algorithm
            sources.forEach { $0.renderingAlgorithm = algorithm }
            log("rendering algorithm -> \(name(of: algorithm))")
        }
    }

    // MARK: - Preparation (engine queue)

    private func prepareLocked() throws {
        guard state == .idle else { return }

        log("step 1: configuring audio session")
        try configureSession()
        graphSampleRate = hardwareSampleRate()
        log("step 2: session ready, hardware \(Int(graphSampleRate)) Hz")

        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: graphSampleRate, channels: 2) else {
            throw RearArcEngineError.invalidFormat
        }
        if useEnvironment {
            engine.attach(environment)
            if useLimiter {
                engine.attach(limiter)
                engine.connect(environment, to: limiter, format: stereo)
                engine.connect(limiter, to: engine.mainMixerNode, format: stereo)
            } else {
                engine.connect(environment, to: engine.mainMixerNode, format: stereo)
            }
            configureEnvironment()
        } else {
            // Without the Apple environment node nothing else touches the main mixer. Preparing a completely
            // empty engine is not safe, so create mixer -> output now; our own nodes attach to this mixer later.
            _ = engine.mainMixerNode
        }
        log("step 3: base graph ready (environment node \(useEnvironment ? "on" : "off"))")
        registerObservers()
        if useEnvironment {
            engine.prepare()                   // optional: start() prepares anyway
        }

        state = .prepared
        log("prepared: graph \(Int(graphSampleRate)) Hz stereo, sources mono, algorithm \(name(of: renderingAlgorithm)), output headphones")
        logRoute("session")
    }

    /// The audio session is shared by the whole app. It is configured ONCE; a second engine (the tests)
    /// must not change its sample rate or buffer size underneath the music engine.
    private static var sessionConfigured = false

    private func configureSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if RearArcEngine.sessionConfigured {
            try? session.setActive(true)
            return
        }
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try? session.setPreferredSampleRate(48_000)          // a preference, not a requirement
            try? session.setPreferredIOBufferDuration(0.020)
            try session.setActive(true)
            RearArcEngine.sessionConfigured = true
        } catch {
            throw RearArcEngineError.sessionConfigurationFailed(error)
        }
        #endif
    }

    private func hardwareSampleRate() -> Double {
        #if os(iOS)
        let rate = AVAudioSession.sharedInstance().sampleRate
        #else
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        #endif
        return rate > 0 ? rate : 48_000
    }

    private func configureEnvironment() {
        // Binaural rendering is only produced for headphone output.
        environment.outputType = .headphones

        // Listener fixed at the origin looking down -z (x = right, y = up, +z = behind the listener).
        environment.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
        environment.listenerAngularOrientation = AVAudio3DAngularOrientation(yaw: 0, pitch: 0, roll: 0)

        let distance = environment.distanceAttenuationParameters
        distance.distanceAttenuationModel = .inverse
        distance.referenceDistance = referenceDistance
        distance.maximumDistance = 100
        distance.rolloffFactor = rolloffFactor

        // Small room so sources sit outside the head; sent per source via reverbBlend.
        let reverb = environment.reverbParameters
        reverb.enable = true
        reverb.loadFactoryReverbPreset(.mediumRoom)
        reverb.level = -18
    }

    // MARK: - Sources (engine queue)

    private func makeSourceLocked() throws -> AVAudioPlayerNode {
        guard state != .idle else { throw RearArcEngineError.notPrepared }
        guard useEnvironment else { throw RearArcEngineError.environmentDisabled }
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: graphSampleRate, channels: 1) else {
            throw RearArcEngineError.invalidFormat
        }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: environment, format: mono)

        // renderingAlgorithm is a per-SOURCE property (AVAudio3DMixing), not an environment property.
        node.renderingAlgorithm = renderingAlgorithm
        node.sourceMode = .spatializeIfMono
        node.reverbBlend = 8
        // Never leave a source at the origin (it would collapse inside the head).
        node.position = AVAudio3DPoint(x: 0, y: 0, z: 1.5)

        sources.append(node)
        log("source #\(sources.count) attached (\(node.outputFormat(forBus: 0).channelCount) ch into environment, must be 1)")
        return node
    }

    private func makeBypassSourceLocked() throws -> AVAudioPlayerNode {
        guard state != .idle else { throw RearArcEngineError.notPrepared }
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: graphSampleRate, channels: 2) else {
            throw RearArcEngineError.invalidFormat
        }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: stereo)
        log("bypass stereo source attached (no 3D)")
        return node
    }

    private func connectDirectLocked(_ node: AVAudioNode) throws {
        guard state != .idle else { throw RearArcEngineError.notPrepared }
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: graphSampleRate, channels: 2) else {
            throw RearArcEngineError.invalidFormat
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: stereo)
        log("direct stereo node attached (no 3D)")
    }

    private func connectDirectWithReverbLocked(_ node: AVAudioNode) throws -> AVAudioUnitReverb {
        guard state != .idle else { throw RearArcEngineError.notPrepared }
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: graphSampleRate, channels: 2) else {
            throw RearArcEngineError.invalidFormat
        }
        let reverb = AVAudioUnitReverb()
        reverb.loadFactoryPreset(.mediumRoom)
        reverb.wetDryMix = 0
        engine.attach(node)
        engine.attach(reverb)
        engine.connect(node, to: reverb, format: stereo)
        engine.connect(reverb, to: engine.mainMixerNode, format: stereo)
        log("direct stereo node -> reverb -> mixer attached (no 3D node)")
        return reverb
    }

    // MARK: - Start / stop (engine queue)

    private func startLocked() throws {
        switch state {
        case .idle: throw RearArcEngineError.notPrepared
        case .running where engine.isRunning: return
        default: break
        }
        do {
            try engine.start()
        } catch {
            throw RearArcEngineError.engineStartFailed(error)
        }
        state = .running
        log("running (hardware \(Int(hardwareSampleRate())) Hz)")
    }

    private func ensureRunningLocked() throws {
        guard state != .idle else { throw RearArcEngineError.notPrepared }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        if !engine.isRunning {
            state = .prepared
            try startLocked()
            log("recovered: the engine had been stopped, restarted")
        } else if state != .running {
            state = .running
        }
    }

    private func stopLocked() {
        sources.forEach { $0.stop() }
        engine.stop()
        if state == .running || state == .interrupted { state = .prepared }
        log("stopped")
    }

    // MARK: - System events (hop onto the engine queue first)

    private func registerObservers() {
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) {
            [weak self] _ in
            self?.queue.async { self?.handleConfigurationChange() }
        })

        #if os(iOS)
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) {
            [weak self] note in
            let info = note.userInfo
            self?.queue.async { self?.handleInterruption(info) }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) {
            [weak self] note in
            let info = note.userInfo
            self?.queue.async { self?.handleRouteChange(info) }
        })
        #endif
    }

    /// CoreAudio stops the engine itself when the hardware format changes (e.g. earbuds connect).
    private func handleConfigurationChange() {
        guard state == .running else { return }
        log("configuration changed (hardware now \(Int(hardwareSampleRate())) Hz), restarting")
        state = .prepared
        do {
            try startLocked()
            DispatchQueue.main.async { [weak self] in self?.onEngineRestarted?() }
        } catch {
            log("ERROR restart failed: \(error)")
        }
    }

    #if os(iOS)
    private func handleInterruption(_ info: [AnyHashable: Any]?) {
        guard let raw = info?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            guard state == .running else { return }
            state = .interrupted
            log("interruption began")
            DispatchQueue.main.async { [weak self] in self?.onInterrupted?() }
        case .ended:
            let optionRaw = info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionRaw).contains(.shouldResume)
            guard state == .interrupted, shouldResume else { return }
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                state = .prepared
                try startLocked()
                DispatchQueue.main.async { [weak self] in self?.onEngineRestarted?() }
            } catch {
                log("ERROR resume after interruption failed: \(error)")
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ info: [AnyHashable: Any]?) {
        guard let raw = info?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        logRoute("route change (reason \(reason.rawValue))")
        guard reason == .oldDeviceUnavailable, state == .running else { return }
        log("output device removed, stopping (binaural audio is meaningless on speakers)")
        stopLocked()
        DispatchQueue.main.async { [weak self] in self?.onRouteLost?() }
    }

    private func logRoute(_ prefix: String) {
        let s = AVAudioSession.sharedInstance()
        let route = s.currentRoute.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        log("\(prefix): sr=\(Int(s.sampleRate))Hz io_buffer=\(String(format: "%.1f", s.ioBufferDuration * 1000))ms "
            + "out_latency=\(String(format: "%.1f", s.outputLatency * 1000))ms route=[\(route)]")
        if s.currentRoute.outputs.contains(where: { $0.portType == .builtInSpeaker }) {
            log("WARN output is the built-in speaker; 8D needs headphones")
        }
    }
    #else
    private func logRoute(_ prefix: String) {}
    #endif

    private func name(of algorithm: AVAudio3DMixingRenderingAlgorithm) -> String {
        switch algorithm {
        case .HRTFHQ: return "HRTFHQ"
        case .HRTF: return "HRTF"
        default: return "other(\(algorithm.rawValue))"
        }
    }

    private func log(_ message: String) { print("[RearArc] \(message)") }
}
