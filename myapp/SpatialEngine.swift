import AVFoundation

enum SpatialEngineError: Error, CustomStringConvertible {
    case hrtfUnavailable
    var description: String { "the HRTF data could not be decoded (HRTFData.swift)" }
}

/// Playback layer:
///   file -> TrackFeeder (bass / left highs / right highs) -> AudioRing -> HRTFMusicRenderer
///        -> real HRTFs + anchored room -> late reverb -> RearArcEngine (session + AVAudioEngine) -> earbuds
/// No Apple 3D node is involved. Pause/resume is instant (the renderer goes silent and keeps its buffer);
/// seek refills the ring; preset changes (period, offset, radius, reverb) apply live.
/// The playhead is the renderer's sample counter, so the orbit and the UI clock can never disagree.
final class SpatialEngine: @unchecked Sendable {

    private let core = RearArcEngine(useEnvironment: false)
    private var renderer: HRTFMusicRenderer?
    private var reverb: AVAudioUnitReverb?
    private var sampleRate = 44_100.0

    private let stateLock = NSLock()
    private var primed = false                    // ring holds audio for `pausedTime` / the playhead
    private var pausedTime = 0.0
    private var storedDuration = 0.0

    private let feederQueue = DispatchQueue(label: "engine.feeder", qos: .utility)
    private var feeder: TrackFeeder?              // feederQueue only
    private var feederEnded = false               // feederQueue only
    private var refillTimer: DispatchSourceTimer? // feederQueue only
    private var lastUnderruns = 0                 // feederQueue only
    private let preset = Locked(Preset.classic)
    private var reverbTarget: Float = 0            // main queue only
    private var presetReverb: Float = 0            // main queue only: the preset's late-reverb amount
    private var stereoActive = false               // main queue only
    private var reverbTimer: DispatchSourceTimer?  // main queue only
    private let log = DiagnosticsLogger.shared

    /// All called on the main queue.
    var onFinished: (() -> Void)?
    var onInterrupted: (() -> Void)?              // playback was paused by a system interruption
    var onRecovered: (() -> Void)?                // engine is running again (interruption ended / route changed)
    var onRouteLost: (() -> Void)?                // headphones unplugged; playback is paused

    var currentPreset: Preset { preset.value }
    var duration: Double { stateLock.lock(); defer { stateLock.unlock() }; return storedDuration }
    var isPlaying: Bool { renderer?.isRunning ?? false }

    // MARK: Setup

    func prepare() throws {
        core.onEngineRestarted = { [weak self] in
            self?.log.event("AUDIO", "engine restarted (the renderer keeps its buffer)")
            self?.onRecovered?()
        }
        core.onInterrupted = { [weak self] in self?.handleInterrupted() }
        core.onRouteLost = { [weak self] in self?.handleRouteLost() }

        log.event("AUDIO", "setup 1/5: preparing engine")
        try core.prepare()
        sampleRate = core.sampleRate

        log.event("AUDIO", "setup 2/5: decoding HRTF data and creating the renderer")
        guard let r = HRTFMusicRenderer(sampleRate: sampleRate) else { throw SpatialEngineError.hrtfUnavailable }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw RearArcEngineError.invalidFormat
        }
        log.event("AUDIO", "setup 3/5: connecting renderer -> reverb -> mixer")
        reverb = try core.connectDirectWithReverb(r.makeNode(format: format))
        renderer = r
        log.event("AUDIO", "setup 4/5: starting engine")
        try core.start()
        log.event("AUDIO", "setup 5/5: starting refill timer")
        startRefillTimer()
        log.event("AUDIO", "HRTF music renderer ready (\(Int(sampleRate)) Hz): real HRTFs + anchored room, instant pause, live presets")
    }

    // MARK: Track control

    func load(url: URL) throws {
        stop()
        let crossover = preset.value.crossoverHz
        let rate = sampleRate
        var dur = 0.0
        try feederQueue.sync {
            let f = try TrackFeeder(url: url, engineSampleRate: rate, crossoverHz: crossover)
            feeder = f
            feederEnded = false
            dur = f.duration
        }
        stateLock.lock(); storedDuration = dur; pausedTime = 0; primed = false; stateLock.unlock()
    }

    /// Resume if the ring is primed (instant), otherwise start from `time` (or the paused position).
    func play(from time: Double? = nil) {
        guard let renderer else { return }
        recoverAudio()                            // restart the engine first if anything stopped it
        stateLock.lock()
        let resume = (time == nil && primed)
        let t = time ?? pausedTime
        stateLock.unlock()

        if resume {
            renderer.isRunning = true
            log.event("AUDIO", "resume at \(String(format: "%.1f", renderer.trackTime))s")
            return
        }
        log.event("AUDIO", "play from \(String(format: "%.1f", t))s")
        feederQueue.async { [weak self] in self?.prime(from: t, thenPlay: true) }
    }

    func pause() {
        guard let renderer else { return }
        let t = renderer.isRunning ? renderer.trackTime : pausedTimeValue()
        renderer.isRunning = false
        stateLock.lock(); pausedTime = t; stateLock.unlock()
        log.event("AUDIO", "paused at \(String(format: "%.1f", t))s")
    }

    func stop() {
        renderer?.isRunning = false
        stateLock.lock(); primed = false; pausedTime = 0; stateLock.unlock()
    }

    func seek(to time: Double) {
        let t = max(0, min(time, duration))
        let wasPlaying = isPlaying
        stateLock.lock(); pausedTime = t; stateLock.unlock()
        feederQueue.async { [weak self] in self?.prime(from: t, thenPlay: wasPlaying) }
    }

    // MARK: Clock (read by the ControlLoop and the UI)

    func currentTrackTime() -> Double {
        if let renderer, renderer.isRunning { return min(renderer.trackTime, duration) }
        return pausedTimeValue()
    }

    // MARK: Scene control

    /// 8D = orbit, otherwise fixed stage + head tracking.
    func setOrbitEnabled(_ on: Bool) {
        renderer?.orbitEnabled = on
        log.event("AUDIO", "mode -> \(on ? "8D orbit" : "Spatial (head tracked)")")
    }

    func resetHead() { renderer?.headYawRightDegrees = 0 }

    /// Early reflections of the virtual room on/off (late reverb stays with the preset).
    func setRoomEnabled(_ on: Bool) {
        renderer?.roomEnabled = on
        log.event("AUDIO", "room reflections \(on ? "ON" : "OFF")")
    }

    /// Spatial mode: head yaw arrives as the pose's listener yaw (turning right = negative).
    func apply(_ pose: SpatialPose) {
        renderer?.headYawRightDegrees = Double(-pose.listenerYawDegrees)
    }

    /// Period, offset, speed variation, radius and reverb apply live; crossoverHz applies on the next play/seek.
    func applyPreset(_ p: Preset) {
        preset.value = p
        guard let renderer else { return }
        renderer.lapSeconds = p.period
        renderer.speedVariation = p.speedVariation
        renderer.stereoOffsetDegrees = p.stereoOffsetDegrees
        renderer.radius = p.radius
        renderer.reflectionLevel = p.roomLevel
        presetReverb = p.reverbBlend
        setReverbMix(stereoActive ? 0 : presetReverb)
    }

    /// Plain stereo, like a normal music player: no HRTF, no room, no reverb. Blends smoothly.
    func setStereoMode(_ on: Bool) {
        stereoActive = on
        renderer?.stereoMode = on
        setReverbMix(on ? 0 : presetReverb)
        log.event("AUDIO", "mode -> \(on ? "plain stereo" : "spatial processing")")
    }

    /// Restarts the audio engine / session if something left them stopped (e.g. after a test or a route change).
    func recoverAudio() {
        do { try core.ensureRunning() } catch { log.event("AUDIO", "ERROR could not recover the engine: \(error)") }
    }

    /// Late reverb amount, glided over ~0.3 s so changing a preset never clicks. Main queue only.
    func setReverbMix(_ target: Float) {
        reverbTarget = target
        guard reverbTimer == nil, reverb != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self, let reverb = self.reverb else { return }
            let current = reverb.wetDryMix
            let next = current + (self.reverbTarget - current) * 0.2
            if abs(self.reverbTarget - next) < 0.15 {
                reverb.wetDryMix = self.reverbTarget
                self.reverbTimer?.cancel()
                self.reverbTimer = nil
            } else {
                reverb.wetDryMix = next
            }
        }
        timer.resume()
        reverbTimer = timer
    }

    /// Live controls (override the preset until another preset is chosen).
    func setDistance(_ meters: Float) { renderer?.radius = meters }                  // how far the orb circles
    func setWidth(_ degrees: Double) { renderer?.stereoOffsetDegrees = degrees }      // 8D: 0 = one point, wider = stage
    func setSpatialWidth(_ degrees: Double) { renderer?.spatialWidthDegrees = degrees } // Spatial: left/right track angle
    func setRoomAmount(_ level: Float) { renderer?.reflectionLevel = level }          // early reflections level

    // MARK: Feeding (feederQueue)

    /// Re-read the file from `t`, refill the ring and (optionally) start rendering.
    private func prime(from t: Double, thenPlay: Bool) {
        guard let renderer, let feeder else { return }
        renderer.isRunning = false
        feeder.seek(toSeconds: t, crossoverHz: preset.value.crossoverHz)
        renderer.endOfStream = false
        renderer.reset(trackTime: t)
        feederEnded = false
        fillRing(minSeconds: 1.5)

        stateLock.lock(); primed = true; pausedTime = t; stateLock.unlock()
        if thenPlay { renderer.isRunning = true }
    }

    /// Top the ring up with 1 s chunks. With `minSeconds`, stop as soon as that much is buffered.
    private func fillRing(minSeconds: Double? = nil) {
        guard let renderer, let feeder else { return }
        let chunkFrames = Int(sampleRate)
        while !feederEnded {
            if let minSeconds, Double(renderer.ring.availableFrames()) >= minSeconds * sampleRate { break }
            guard renderer.ring.freeFrames() >= chunkFrames + 64 else { break }
            do {
                guard let chunk = try feeder.nextChunk() else {
                    feederEnded = true
                    renderer.endOfStream = true
                    break
                }
                guard let b = chunk.bass.floatChannelData?[0],
                      let l = chunk.left.floatChannelData?[0],
                      let r = chunk.right.floatChannelData?[0],
                      let originalLeft = chunk.originalLeftPointer,
                      let originalRight = chunk.originalRightPointer else { break }
                _ = renderer.ring.write([UnsafePointer(b), UnsafePointer(l), UnsafePointer(r), originalLeft, originalRight],
                                        frames: Int(chunk.bass.frameLength))
            } catch {
                log.event("FEED", "ERROR \(error)")
                feederEnded = true
                renderer.endOfStream = true
            }
        }
    }

    private func startRefillTimer() {
        feederQueue.async { [self] in
            guard refillTimer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: feederQueue)
            t.schedule(deadline: .now() + 0.1, repeating: .milliseconds(50), leeway: .milliseconds(10))
            t.setEventHandler { [weak self] in self?.refillTick() }
            t.resume()
            refillTimer = t
        }
    }

    private func refillTick() {
        guard let renderer else { return }
        stateLock.lock(); let isPrimed = primed; stateLock.unlock()
        guard isPrimed else { return }

        fillRing()

        log.gauge("AUDIO.ring_s", Double(renderer.ring.availableFrames()) / sampleRate)
        log.gauge("AUDIO.render_load_pct", renderer.takePeakLoadPercent())   // must stay well below 100
        let limiter = renderer.takeLimiterStats()
        log.gauge("AUDIO.peak_db", limiter.peakDb)                           // loudest signal before limiting
        log.gauge("AUDIO.limiter_gr_db", limiter.reductionDb)                // 0 = never limited; > 6 = mix too hot
        log.gauge("ORB.az_deg", renderer.azimuthDegrees)
        log.gauge("ORB.head_deg", renderer.headYawRightDegrees)
        let u = renderer.underruns
        if u != lastUnderruns { log.count("AUDIO.underruns", u - lastUnderruns); lastUnderruns = u }

        if renderer.drained && feederEnded && renderer.isRunning { finishPlayback() }
    }

    private func finishPlayback() {
        renderer?.isRunning = false
        stateLock.lock(); primed = false; pausedTime = 0; stateLock.unlock()
        log.event("AUDIO", "track finished")
        DispatchQueue.main.async { [weak self] in self?.onFinished?() }
    }

    // MARK: Core engine events (main queue)

    private func handleInterrupted() {
        pause()
        onInterrupted?()
    }

    private func handleRouteLost() {
        pause()
        onRouteLost?()
    }

    private func pausedTimeValue() -> Double {
        stateLock.lock(); defer { stateLock.unlock() }
        return pausedTime
    }
}
