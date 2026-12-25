import SwiftUI
import AVFoundation
import MediaPlayer

/// UI-facing glue: owns the library, the engine, the control loop, the head tracker and the lock-screen controls.
/// No audio maths here.
@MainActor
final class PlayerModel: ObservableObject {
    // Now playing
    @Published var currentTrack: Track?
    @Published var isPlaying = false
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var repeatAll = false
    @Published var shuffle = false
    @Published private(set) var artwork: UIImage?
    @Published private(set) var artworkBackdrop: UIImage?          // 48 px copy: the blurred player background
    @Published private(set) var lyrics: LyricsContent?
    @Published private(set) var lyricsStatus: String?              // "Searching for synced lyrics…" etc.
    @Published private(set) var queue: [Track] = []

    // Sound
    @Published var selectedPreset: Preset = .hrtfTest
    @Published var distance = Double(Preset.hrtfTest.radius)
    @Published var width = Preset.hrtfTest.stereoOffsetDegrees           // 8D: speaker pair around the orbit angle
    @Published var widthSpatial = 30.0                                   // Spatial: left/right track angle (30 = AirPods-like)
    @Published var roomAmount = Double(Preset.hrtfTest.roomLevel)
    @Published var mode: PlaybackMode = .eightD
    @Published var invertHead = false
    @Published var roomEnabled = true

    // Head tracking
    @Published var showCalibration = false
    @Published private(set) var calibrationProfile: HeadCalibrationProfile?

    // Lab
    @Published var activeCheck: CheckSuite?
    @Published var errorText: String?
    var isScrubbing = false

    let library = MusicLibrary()
    let tracker = HeadTracker()

    private var audioCheck: AudioCheck?               // created per test and released afterwards (saves memory)
    private let nowPlaying = NowPlayingCenter()
    private var engine: SpatialEngine?
    private var control: ControlLoop?
    private var uiTimer: Timer?
    private var wasPlayingBeforeInterruption = false
    private var playRequestedAt = Date.distantPast
    private var lyricsTask: Task<Void, Never>?
    private var smoothTime = 0.0                                    // smooth playhead for the scrubber and lyrics
    private var smoothStamp = ProcessInfo.processInfo.systemUptime
    private var latencyValue = 0.0
    private var latencyStamp = 0.0
    private let log = DiagnosticsLogger.shared

    var activeWidth: Double { mode == .spatial ? widthSpatial : width }

    // MARK: Setup

    func setup() {
        guard engine == nil else { return }
        log.startReporting()

        let eng = SpatialEngine()
        do {
            try eng.prepare()
            eng.applyPreset(selectedPreset)
            eng.setSpatialWidth(widthSpatial)
        } catch {
            errorText = "Audio setup failed: \(error)"
            log.event("APP", "ERROR setup: \(error)")
            return
        }
        engine = eng
        eng.setOrbitEnabled(mode == .eightD)
        eng.setRoomEnabled(roomEnabled)
        control = ControlLoop(engine: eng, provider: OrbitPose())

        eng.onFinished = { [weak self] in Task { @MainActor in self?.handleFinished() } }
        eng.onInterrupted = { [weak self] in Task { @MainActor in self?.handleInterrupted() } }
        eng.onRecovered = { [weak self] in Task { @MainActor in self?.handleRecovered() } }
        eng.onRouteLost = { [weak self] in Task { @MainActor in self?.handleRouteLost() } }

        nowPlaying.configure(
            play: { [weak self] in self?.play() },
            pause: { [weak self] in self?.pause() },
            toggle: { [weak self] in self?.togglePlay() },
            next: { [weak self] in self?.next() },
            previous: { [weak self] in self?.previous() },
            seek: { [weak self] time in self?.seek(to: time) })

        // The camera stays OFF at launch. It is only used for Spatial mode and for calibration.
        calibrationProfile = HeadCalibrationStore.load()
        tracker.applyCalibration(calibrationProfile)
        showCalibration = (calibrationProfile == nil && !HeadCalibrationStore.skipped)

        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshState() }
        }
    }

    // MARK: Library and queue

    /// Add the picked files (songs, and .lrc/.txt lyrics with matching names). If nothing is loaded yet, the first
    /// new song starts playing.
    func addFiles(_ urls: [URL]) {
        Task {
            let added = await library.importFiles(urls)
            if currentTrack == nil, let first = added.first { open(first, in: library.tracks) }
        }
    }

    func addLyrics(from url: URL) {
        guard let track = currentTrack else { return }
        Task {
            await library.setLyrics(from: url, for: track)
            refreshCurrentTrack()
        }
    }

    func setArtwork(from url: URL) {
        guard let track = currentTrack else { return }
        Task {
            await library.setArtwork(from: url, for: track)
            refreshCurrentTrack()
        }
    }

    /// Opens a song. `list` is the queue to continue through (an album, the song list ...); nil keeps the library order.
    func open(_ track: Track, in list: [Track]? = nil, autoplay: Bool = true) {
        guard let engine else { return }
        if activeCheck != nil { stopCheck() }
        if let list { queue = list } else if !queue.contains(where: { $0.id == track.id }) { queue = library.tracks }
        pause()
        do {
            try engine.load(url: library.url(for: track))
            currentTrack = track
            duration = engine.duration
            position = 0
            errorText = nil
            log.event("APP", "loaded \(track.title)")
            log.memory("song loaded")
            loadDetails(for: track)
            updateNowPlaying()
            if autoplay { play() }
        } catch {
            errorText = "Can't open \(track.title): \(error.localizedDescription)"
            log.event("APP", "ERROR load: \(error)")
        }
    }

    func remove(_ track: Track) {
        if currentTrack?.id == track.id {
            pause()
            engine?.stop()
            currentTrack = nil
            artwork = nil
            artworkBackdrop = nil
            lyrics = nil
            duration = 0
            position = 0
            updateNowPlaying()
        }
        queue.removeAll { $0.id == track.id }
        library.remove(track)
    }

    func next() { _ = advance(by: 1, wrap: true) }

    func previous() {
        if position > 3 { seek(to: 0) } else { _ = advance(by: -1, wrap: true) }
    }

    /// Opens the neighbouring song. Returns false at the end of the queue when `wrap` is off.
    @discardableResult
    private func advance(by delta: Int, wrap: Bool) -> Bool {
        let list = queue.isEmpty ? library.tracks : queue
        guard !list.isEmpty else { return false }
        if shuffle, delta > 0, list.count > 1,
           let pick = list.filter({ $0.id != currentTrack?.id }).randomElement() {
            open(pick)
            return true
        }
        guard let current = currentTrack, let index = list.firstIndex(where: { $0.id == current.id }) else {
            open(list[0], in: list)
            return true
        }
        var target = index + delta
        if target < 0 || target >= list.count {
            guard wrap else { return false }
            target = (target + list.count) % list.count
        }
        open(list[target])
        return true
    }

    /// Cover art and lyrics of the current song, loaded in the background.
    private func loadDetails(for track: Track) {
        artwork = nil
        artworkBackdrop = nil
        lyrics = nil
        lyricsStatus = nil
        lyricsTask?.cancel()
        let artworkURL = library.artworkURL(for: track)
        let lyricsURL = library.lyricsURL(for: track)
        Task {
            if let artworkURL, let image = await ArtworkStore.shared.image(at: artworkURL, maxPixel: 800),
               currentTrack?.id == track.id {
                artwork = image
                updateNowPlaying()
                if let tiny = await ArtworkStore.shared.image(at: artworkURL, maxPixel: 48), currentTrack?.id == track.id {
                    artworkBackdrop = tiny
                }
            }
            if let lyricsURL, let content = await Self.readLyrics(lyricsURL), currentTrack?.id == track.id {
                lyrics = content
            }
            // Embedded lyrics (Apple Music files) have no timestamps: look for a synced version, once per song.
            let alreadyLooked = library.tracks.first(where: { $0.id == track.id })?.lyricsLookupDone ?? false
            if currentTrack?.id == track.id, !(lyrics?.isSynced ?? false), !alreadyLooked {
                startLyricsLookup(for: track)
            }
        }
    }

    /// Menu action: search for synced lyrics now (also retries songs where nothing was found before).
    func findSyncedLyrics() {
        guard let track = currentTrack else { return }
        startLyricsLookup(for: track)
    }

    private func startLyricsLookup(for track: Track) {
        lyricsTask?.cancel()
        lyricsStatus = "Searching for synced lyrics…"
        lyricsTask = Task { [weak self] in
            let found = await LyricsService.lookup(title: track.title, artist: track.artist,
                                                   album: track.album, duration: track.duration)
            guard let self, !Task.isCancelled, self.currentTrack?.id == track.id else { return }
            if let synced = found?.synced {
                self.library.saveLyrics(synced, synced: true, for: track)
                self.lyricsStatus = "Synced lyrics added"
                self.refreshCurrentTrack()
            } else if let plain = found?.plain, self.lyrics == nil {
                self.library.saveLyrics(plain, synced: false, for: track)
                self.lyricsStatus = "Lyrics added (no synced version exists)"
                self.refreshCurrentTrack()
            } else if found == nil {
                self.lyricsStatus = "Can't reach the lyrics service. Check the connection."
            } else {
                self.library.markLyricsLookupDone(track)
                self.lyricsStatus = "No synced lyrics found for this song"
            }
            self.log.event("LYRICS", "\(track.title): \(self.lyricsStatus ?? "")")
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self.currentTrack?.id == track.id { self.lyricsStatus = nil }
        }
    }

    /// Nudge the lyrics later (+) or earlier (-); remembered per song. 0 resets.
    func shiftLyrics(by seconds: Double) {
        guard let track = currentTrack else { return }
        let target = seconds == 0 ? 0 : track.lyricsOffset + seconds
        library.setLyricsOffset(target, for: track)
        if let updated = library.tracks.first(where: { $0.id == track.id }) { currentTrack = updated }
        lyricsStatus = String(format: "Lyrics timing %+.1f s", currentTrack?.lyricsOffset ?? 0)
    }

    /// The position the lyrics follow: what you hear, shifted by this song's timing offset.
    func lyricsTime() -> Double { heardTime() - (currentTrack?.lyricsOffset ?? 0) }

    private func refreshCurrentTrack() {
        guard let id = currentTrack?.id, let updated = library.tracks.first(where: { $0.id == id }) else { return }
        currentTrack = updated
        loadDetails(for: updated)
    }

    nonisolated private static func readLyrics(_ url: URL) async -> LyricsContent? {
        await Task.detached(priority: .utility) { () -> LyricsContent? in
            guard let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1))
            else { return nil }
            let parsed = LyricsParser.parse(text)
            return parsed.lines.isEmpty ? nil : parsed
        }.value
    }

    // MARK: Transport

    func togglePlay() {
        if isPlaying { pause(); return }
        if currentTrack == nil, let first = library.tracks.first { open(first, in: library.tracks); return }
        play()
    }

    func play() {
        if activeCheck != nil { stopCheck() }
        guard let engine, duration > 0 else { return }
        playRequestedAt = Date()
        smoothTime = position
        smoothStamp = ProcessInfo.processInfo.systemUptime
        engine.play()
        if mode == .spatial { control?.start() }
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        engine?.pause()
        control?.stop()
        isPlaying = false
        updateNowPlaying()
    }

    /// Playhead for smooth animation: the audio clock, advanced by the system clock between its updates, so the
    /// scrubber and lyrics move every frame instead of in 4-per-second steps.
    func liveTime() -> Double {
        let now = ProcessInfo.processInfo.systemUptime
        guard isPlaying, let engine else {
            smoothTime = position
            smoothStamp = now
            return position
        }
        let dt = min(now - smoothStamp, 0.1)
        smoothStamp = now
        smoothTime += dt
        let error = engine.currentTrackTime() - smoothTime
        if abs(error) > 0.3 { smoothTime += error } else { smoothTime += error * min(1, dt * 6) }
        return min(smoothTime, max(duration, 0))
    }

    /// What you are hearing right now: the audio clock runs ahead of the sound by the output latency
    /// (about 0.18 s on Bluetooth earbuds), so lyrics and the scrubber follow `liveTime() - latency`.
    func heardTime() -> Double {
        guard isPlaying else { return position }
        let now = ProcessInfo.processInfo.systemUptime
        if now - latencyStamp > 2 {
            latencyValue = AVAudioSession.sharedInstance().outputLatency
            latencyStamp = now
        }
        return max(0, liveTime() - latencyValue)
    }

    func seek(to t: Double) {
        engine?.seek(to: t)
        position = t
        smoothTime = t
        updateNowPlaying()
    }

    private func updateNowPlaying() {
        nowPlaying.update(track: currentTrack, artwork: artwork, position: position, duration: duration, isPlaying: isPlaying)
    }

    // MARK: Lab (tests)

    /// Start the suite, or stop it if it is already running. Playback is paused while a suite runs.
    func toggleCheck(_ suite: CheckSuite) {
        if activeCheck == suite { stopCheck(); return }
        if activeCheck != nil { stopCheck() }
        pause()
        if suite == .spatial { tracker.start() }                 // camera + wireframe window
        let check = AudioCheck(tracker: tracker)
        audioCheck = check
        check.onFinished = { [weak self] in
            Task { @MainActor in self?.checkFinished() }
        }
        log.memory("test starting")
        do {
            try check.start(suite)
            activeCheck = suite
            errorText = nil
        } catch {
            errorText = "Check failed: \(error)"
            log.event("APP", "ERROR check: \(error)")
            audioCheck = nil
            if suite == .spatial && mode != .spatial { tracker.stop() }
        }
    }

    private func stopCheck() {
        audioCheck?.stop()
        checkFinished()
    }

    private func checkFinished() {
        if activeCheck == .spatial && mode != .spatial { tracker.stop() }
        activeCheck = nil
        audioCheck = nil                    // frees the test engine, its HRTF bank and noise buffers
        log.memory("test finished")
        engine?.recoverAudio()              // the test had its own engine: make sure the music engine is running
    }

    // MARK: Sound

    func select(_ preset: Preset) {
        selectedPreset = preset
        engine?.applyPreset(preset)
        distance = Double(preset.radius)
        width = preset.stereoOffsetDegrees
        roomAmount = Double(preset.roomLevel)
        log.event("APP", "preset -> \(preset.name) (crossover change applies on next play/seek)")
    }

    func setMode(_ newMode: PlaybackMode) {
        guard newMode != mode else { return }
        mode = newMode
        switch newMode {
        case .eightD:
            engine?.setStereoMode(false)
            engine?.setOrbitEnabled(true)          // the renderer orbits by itself (sample-accurate)
            engine?.resetHead()
            control?.stop()
            if activeCheck != .spatial && !showCalibration { tracker.stop() }
        case .stereo:
            engine?.setStereoMode(true)            // plain stereo: no spatial processing, no camera
            engine?.resetHead()
            control?.stop()
            if activeCheck != .spatial && !showCalibration { tracker.stop() }
        case .spatial:
            engine?.setStereoMode(false)
            engine?.setOrbitEnabled(false)
            tracker.start()
            control?.setProvider(HeadPose(tracker: tracker))
            if isPlaying { control?.start() }      // feeds head yaw to the renderer
            if calibrationProfile == nil && !HeadCalibrationStore.skipped { showCalibration = true }
        }
        log.event("APP", "mode -> \(newMode.rawValue)")
    }

    func setDistance(_ meters: Double) {
        distance = meters
        engine?.setDistance(Float(meters))
    }

    /// The Width slider belongs to the current mode: the 8D speaker pair or the Spatial stage.
    func setWidth(_ degrees: Double) {
        if mode == .spatial {
            widthSpatial = degrees
            engine?.setSpatialWidth(degrees)
        } else {
            width = degrees
            engine?.setWidth(degrees)
        }
    }

    func setRoomAmount(_ level: Double) {
        roomAmount = level
        engine?.setRoomAmount(Float(level))
    }

    func setRoom(_ on: Bool) {
        roomEnabled = on
        engine?.setRoomEnabled(on)
    }

    func recenter() { tracker.recenter() }

    func setInvert(_ value: Bool) {
        invertHead = value
        tracker.setInverted(value)
    }

    // MARK: Head-tracking calibration

    func openCalibration() { showCalibration = true }

    func skipCalibration() {
        HeadCalibrationStore.skipped = true
        showCalibration = false
        stopTrackerIfUnneeded()
    }

    func completeCalibration(_ profile: HeadCalibrationProfile?) {
        if let profile {
            calibrationProfile = profile
            tracker.applyCalibration(profile)
        }
        showCalibration = false
        stopTrackerIfUnneeded()
    }

    /// The camera only runs while Spatial mode or a spatial test needs it.
    private func stopTrackerIfUnneeded() {
        if mode != .spatial && activeCheck != .spatial { tracker.stop() }
    }

    // MARK: Engine events

    /// A song ended: go on to the next one (wrapping only when Repeat is on).
    private func handleFinished() {
        control?.stop()
        isPlaying = false
        position = 0
        if !advance(by: 1, wrap: repeatAll) { updateNowPlaying() }
    }

    private func handleInterrupted() {
        wasPlayingBeforeInterruption = isPlaying
        control?.stop()
        isPlaying = false
        updateNowPlaying()
    }

    private func handleRecovered() {
        if wasPlayingBeforeInterruption {
            wasPlayingBeforeInterruption = false
            play()
        }
    }

    private func handleRouteLost() {
        control?.stop()
        isPlaying = false
        updateNowPlaying()
    }

    /// Runs 4 times a second: progress, and keeps the play button honest about what the engine is doing.
    private func refreshState() {
        guard let engine else { return }
        if activeCheck == nil, isPlaying, !engine.isPlaying, Date().timeIntervalSince(playRequestedAt) > 1.5 {
            isPlaying = false                       // the engine stopped on its own: don't show "playing"
            control?.stop()
            updateNowPlaying()
        }
        guard isPlaying, !isScrubbing else { return }
        position = engine.currentTrackTime()
    }
}
