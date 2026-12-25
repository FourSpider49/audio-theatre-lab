import AVFoundation

/// Guided test suites with plain-language console output. Main thread only.
///
///  .eightD  8D Check      LEFT only -> RIGHT only (plain stereo) -> simple-model 8D orbit (the earlier baseline)
///  .hrtf8D  8D HRTF       orbit with REAL HRTFs (MIT KEMAR): dry -> + early reflections of a virtual room -> + late reverb
///  .spatial Spatial Check camera head tracking; orb fixed in a virtual room (front, right, behind), real HRTFs,
///                         direct sound AND reflections rotate with your head; ends with a room OFF/ON A/B
///  .apple   Apple 3D      Apple's environment node (crashes on this setup; step lines pin the exact call)
///
/// Own engine, own timer. No file pipeline, no control loop, no presets.
final class AudioCheck {

    enum CheckError: Error { case hrtfUnavailable }

    private struct Step {
        enum Kind {
            case plainLeft, plainRight
            case orbit                       // simple-model renderer
            case hrtfOrbit                   // HRTF + room renderer, orbiting
            case hrtfFixed(Double)           // HRTF + room renderer, fixed place in the room (world azimuth)
            case hrtfStage(Double)           // two decorrelated sources (left/right tracks) 30 degrees either side of this azimuth
            case calibrate
            case appleLeft, appleRight, appleOrbit
        }
        let kind: Kind
        let title: String
        let seconds: Double?
        let tag: String
        let cues: CueSet
        let reverb: Float                    // late reverb amount (AVAudioUnitReverb wet/dry, 0...100)
        let room: Bool                       // early reflections on/off (HRTF renderer only)
        let roomLevel: Float

        init(_ kind: Kind, _ title: String, _ seconds: Double?, tag: String = "own DSP",
             cues: CueSet = .full, reverb: Float = 0, room: Bool = true, roomLevel: Float = 0.5) {
            self.kind = kind; self.title = title; self.seconds = seconds; self.tag = tag
            self.cues = cues; self.reverb = reverb; self.room = room; self.roomLevel = roomLevel
        }
    }

    private let tracker: HeadTracker
    private let core = RearArcEngine(renderingAlgorithm: .HRTFHQ, referenceDistance: 1, rolloffFactor: 0.3)

    private var plain: AVAudioPlayerNode?       // stereo, straight to the main mixer
    private var spatial: AVAudioPlayerNode?     // mono, through Apple's environment node (Apple suite only)
    private var renderer: BinauralOrbitRenderer?
    private var reverb: AVAudioUnitReverb?
    private var hrtfRenderer: HRTFRoomRenderer?
    private var hrtfReverb: AVAudioUnitReverb?
    private var leftBuffer: AVAudioPCMBuffer?
    private var rightBuffer: AVAudioPCMBuffer?
    private var monoBuffer: AVAudioPCMBuffer?

    private var steps: [Step] = []
    private var index = 0
    private var timer: DispatchSourceTimer?
    private var stepStart = 0.0
    private var gapEnd: Double?                 // non-nil while silent between steps
    private var lastLog = -1.0

    private let radius = 2.0
    private let lapSeconds = 8.0
    private let gapSeconds = 0.6

    /// Called on the main queue when a suite ends by itself (not when stopped by the user).
    var onFinished: (() -> Void)?

    init(tracker: HeadTracker) { self.tracker = tracker }

    // MARK: Start / stop

    func start(_ suite: CheckSuite) throws {
        timer?.cancel()
        timer = nil

        try core.prepare()
        if plain == nil { plain = try core.makeBypassSource() }
        if suite == .apple, spatial == nil { spatial = try core.makeSource() }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: core.sampleRate, channels: 2) else {
            throw RearArcEngineError.invalidFormat
        }
        if renderer == nil {
            let r = BinauralOrbitRenderer(sampleRate: core.sampleRate)
            reverb = try core.connectDirectWithReverb(r.makeNode(format: format))
            renderer = r
        }
        if hrtfRenderer == nil, suite == .hrtf8D || suite == .spatial {
            guard let h = HRTFRoomRenderer(sampleRate: core.sampleRate) else {
                print("[CHECK] ERROR the HRTF data could not be decoded (HRTFData.swift)")
                throw CheckError.hrtfUnavailable
            }
            hrtfReverb = try core.connectDirectWithReverb(h.makeNode(format: format))
            hrtfRenderer = h
            print("[CHECK] HRTF bank loaded (MIT KEMAR, \(HRTFData.count) directions, resampled to \(Int(core.sampleRate)) Hz if needed)")
        }
        plain?.volume = 0.5                                     // gentle
        spatial?.volume = 0.5

        let samples = PinkNoise.loop(sampleRate: core.sampleRate)
        leftBuffer = try makeBuffer(samples, layout: .leftOnly)
        rightBuffer = try makeBuffer(samples, layout: .rightOnly)
        monoBuffer = try makeBuffer(samples, layout: .mono)

        steps = makeSteps(for: suite)
        index = 0
        try core.start()

        print("[CHECK] \(suite.rawValue) started (\(steps.count) steps). Wear your earbuds.")
        beginStep(0)

        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        silenceAll()
        reverb?.wetDryMix = 0
        hrtfReverb?.wetDryMix = 0
        core.stop()
        print("[CHECK] stopped")
    }

    // MARK: Suites

    private func makeSteps(for suite: CheckSuite) -> [Step] {
        switch suite {
        case .eightD:
            return [
                Step(.plainLeft, "LEFT ONLY, plain stereo (no 3D). Expect: sound in your LEFT ear only", 4),
                Step(.plainRight, "RIGHT ONLY, plain stereo (no 3D). Expect: sound in your RIGHT ear only", 4),
                Step(.orbit, "SIMPLE-MODEL 8D ORBIT (baseline), 8 s per lap, 2 laps. Expect: front -> right -> behind -> left",
                     16, tag: "simple model", cues: .full, reverb: 12)
            ]
        case .hrtf8D:
            return [
                Step(.hrtfOrbit, "8D HRTF 1/3: real HRTF only, no room. Listen for front vs behind and for height changes",
                     8, tag: "HRTF dry", reverb: 0, room: false),
                Step(.hrtfOrbit, "8D HRTF 2/3: + early reflections of a virtual room. The sound should start to sit OUTSIDE your head",
                     8, tag: "HRTF + room", reverb: 0, room: true),
                Step(.hrtfOrbit, "8D HRTF 3/3: + late reverb, 2 laps. This is the full natural-room version",
                     16, tag: "HRTF + room + reverb", reverb: 18, room: true)
            ]
        case .spatial:
            return [
                Step(.calibrate, "SPATIAL 1/5: CALIBRATE. Look straight at the screen, keep your face in the camera window. Recentering at the end",
                     5, tag: "calibrate"),
                Step(.hrtfStage(0), "SPATIAL 2/5: TWO SOURCES like AirPods: the left track 30 degrees to the left, the right track 30 degrees to the right, in front of you in a virtual room. Turn your head slowly: the whole stage should stay put in the room, with the echo around you",
                     25, tag: "stage front", reverb: 15),
                Step(.hrtfStage(90), "SPATIAL 3/5: the same two-source stage, now to your RIGHT. Turn your head right ~90 degrees: the stage should end up in front of you",
                     20, tag: "stage right", reverb: 15),
                Step(.hrtfStage(0), "SPATIAL 4/5: A/B room OFF (dry HRTF only). Turn your head side to side and notice how the stage flattens toward one ear",
                     10, tag: "A/B room OFF", reverb: 0, room: false),
                Step(.hrtfStage(0), "SPATIAL 5/5: A/B room ON (reflections + reverb). The same head turn should keep sound in both ears and feel 3D",
                     10, tag: "A/B room ON", reverb: 15, room: true)
            ]
        case .apple:
            return [
                Step(.appleLeft, "APPLE 3D source at hard LEFT (x=-2). Expect: sound on your left", 4, tag: "Apple 3D"),
                Step(.appleRight, "APPLE 3D source at hard RIGHT (x=+2). Expect: sound on your right", 4, tag: "Apple 3D"),
                Step(.appleOrbit, "APPLE 3D ORBIT, 8 s per lap. Expect: front -> right -> behind -> left", nil, tag: "Apple 3D")
            ]
        }
    }

    // MARK: Step machine

    private func tick() {
        guard index < steps.count else { return }
        let now = ProcessInfo.processInfo.systemUptime

        if let end = gapEnd {                                   // silence between steps
            if now >= end { index += 1; beginStep(index) }
            return
        }

        let step = steps[index]
        if let length = step.seconds, now - stepStart >= length {
            silenceAll()
            if case .calibrate = step.kind {
                tracker.recenter()
                print("[SPATIAL] recentered: this direction is now 0 degrees")
            }
            if index + 1 >= steps.count {
                print("[CHECK] suite complete")
                stop()
                onFinished?()
                return
            }
            gapEnd = now + gapSeconds
            return
        }
        run(step, t: now - stepStart)
    }

    private func silenceAll() {
        plain?.stop()
        spatial?.stop()
        renderer?.isRunning = false
        hrtfRenderer?.isRunning = false
    }

    private func beginStep(_ i: Int) {
        guard i < steps.count, let plain, let renderer, let leftBuffer, let rightBuffer else { return }
        let step = steps[i]
        stepStart = ProcessInfo.processInfo.systemUptime
        gapEnd = nil
        lastLog = -1

        silenceAll()
        reverb?.wetDryMix = 0
        hrtfReverb?.wetDryMix = 0
        renderer.headYawRightDegrees = 0
        hrtfRenderer?.headYawRightDegrees = 0
        print("[CHECK] \(i + 1)/\(steps.count) \(step.title)")

        switch step.kind {
        case .plainLeft:
            plain.scheduleBuffer(leftBuffer, at: nil, options: .loops)
            plain.play()

        case .plainRight:
            plain.scheduleBuffer(rightBuffer, at: nil, options: .loops)
            plain.play()

        case .orbit:
            reverb?.wetDryMix = step.reverb
            renderer.motion = .orbit
            renderer.cues = step.cues
            renderer.lapSeconds = lapSeconds
            renderer.restart()
            renderer.isRunning = true

        case .hrtfOrbit:
            guard let h = hrtfRenderer else { return }
            hrtfReverb?.wetDryMix = step.reverb
            h.stereoPair = false
            h.motion = .orbit
            h.lapSeconds = lapSeconds
            h.radius = Float(radius)
            h.roomEnabled = step.room
            h.reflectionLevel = step.roomLevel
            h.restart()
            h.isRunning = true

        case .hrtfStage(let azimuth):
            guard let h = hrtfRenderer else { return }
            hrtfReverb?.wetDryMix = step.reverb
            h.stereoPair = true
            h.pairOffsetDegrees = 30
            h.motion = .fixed
            h.fixedAzimuthDegrees = azimuth
            h.radius = Float(radius)
            h.roomEnabled = step.room
            h.reflectionLevel = step.roomLevel
            h.restart()
            h.isRunning = true

        case .hrtfFixed(let azimuth):
            guard let h = hrtfRenderer else { return }
            hrtfReverb?.wetDryMix = step.reverb
            h.stereoPair = false
            h.motion = .fixed
            h.fixedAzimuthDegrees = azimuth
            h.radius = Float(radius)
            h.roomEnabled = step.room
            h.reflectionLevel = step.roomLevel
            h.restart()
            h.isRunning = true

        case .calibrate:
            break                                               // silent: only the camera is checked

        case .appleLeft, .appleRight:
            guard let spatial, let monoBuffer else { return }
            var x: Float = 2
            if case .appleLeft = step.kind { x = -2 }
            print("[CHECK]    -> setting position x=\(x)")
            spatial.position = AVAudio3DPoint(x: x, y: 0, z: 0)
            print("[CHECK]    -> position set")
            print("[CHECK]    -> scheduling noise")
            spatial.scheduleBuffer(monoBuffer, at: nil, options: .loops)
            print("[CHECK]    -> play()")
            spatial.play()
            print("[CHECK]    -> playing")

        case .appleOrbit:
            guard let spatial, let monoBuffer else { return }
            print("[CHECK]    -> setting start position (front)")
            spatial.position = AVAudio3DPoint(x: 0, y: 0, z: Float(-radius))
            print("[CHECK]    -> scheduling noise")
            spatial.scheduleBuffer(monoBuffer, at: nil, options: .loops)
            print("[CHECK]    -> play()")
            spatial.play()
            print("[CHECK]    -> playing; moving the orb")
        }
    }

    private func run(_ step: Step, t: Double) {
        switch step.kind {
        case .orbit:
            guard t - lastLog >= 0.5, let renderer else { return }
            lastLog = t
            logOrbit(tag: step.tag, t: t, degrees: renderer.worldAzimuthDegrees)

        case .hrtfOrbit:
            guard t - lastLog >= 0.5, let h = hrtfRenderer else { return }
            lastLog = t
            logOrbit(tag: step.tag, t: t, degrees: h.worldAzimuthDegrees)

        case .hrtfFixed(let azimuth), .hrtfStage(let azimuth):
            guard let h = hrtfRenderer else { return }
            h.headYawRightDegrees = tracker.headYawDegrees()            // camera -> listener
            guard t - lastLog >= 0.25 else { return }
            lastLog = t
            logSpatial(tag: step.tag, world: azimuth, relative: h.relativeAzimuthDegrees, t: t)

        case .calibrate:
            guard t - lastLog >= 0.5 else { return }
            lastLog = t
            let yaw = tracker.headYawDegrees()
            let face = tracker.currentSnapshot().hasFace
            print("[SPATIAL] calibrate t=\(f(t, 1))s head yaw=\(sf0(yaw))° face=\(face ? "yes" : "NO FACE - move into the camera view")")

        case .appleOrbit:
            moveAppleOrbit(t: t)

        default:
            break
        }
    }

    // MARK: Logging

    private func logOrbit(tag: String, t: Double, degrees deg: Double) {
        let rad = deg * Double.pi / 180.0
        let x = radius * sin(rad)
        let z = -radius * cos(rad)                              // -z is straight ahead, +z is behind
        let lap = Int(t / lapSeconds) + 1
        let lapPercent = Int(t.truncatingRemainder(dividingBy: lapSeconds) / lapSeconds * 100)
        print("[ORB] \(tag) t=\(f(t, 1))s lap \(lap) (\(lapPercent)%)  az=\(f(deg, 0))° \(sector(deg))  "
            + "\(ring(deg))  pos x=\(sf(x)) y=+0.00 z=\(sf(z))")
    }

    private func logSpatial(tag: String, world: Double, relative: Double, t: Double) {
        let yaw = tracker.headYawDegrees()
        let face = tracker.currentSnapshot().hasFace
        let side = yaw > 3 ? "RIGHT" : (yaw < -3 ? "LEFT" : "CENTER")
        print("[SPATIAL] \(tag) t=\(f(t, 1))s head yaw=\(sf0(yaw))° \(side)  orb in room=\(f(world, 0))° \(sector(world))  "
            + "orb vs your head=\(f(relative, 0))° \(sector(relative)) \(ring(relative))  face=\(face ? "yes" : "NO FACE")")
    }

    private func moveAppleOrbit(t: Double) {
        guard let spatial else { return }
        let angle = 2.0 * Double.pi * t / lapSeconds
        spatial.position = AVAudio3DPoint(x: Float(radius * sin(angle)), y: 0, z: Float(-radius * cos(angle)))
        guard t - lastLog >= 0.5 else { return }
        lastLog = t
        var deg = angle * 180.0 / Double.pi
        deg = deg.truncatingRemainder(dividingBy: 360)
        logOrbit(tag: "Apple 3D", t: t, degrees: deg)
    }

    // MARK: Helpers

    /// 45-degree compass sector (0 = front, 90 = right, 180 = behind, 270 = left).
    private func sector(_ deg: Double) -> String {
        let names = ["FRONT", "FRONT-RIGHT", "RIGHT", "REAR-RIGHT", "REAR", "REAR-LEFT", "LEFT", "FRONT-LEFT"]
        var d = deg.truncatingRemainder(dividingBy: 360)
        if d < 0 { d += 360 }
        let index = Int(((d + 22.5).truncatingRemainder(dividingBy: 360)) / 45)
        return names[min(max(index, 0), 7)]
    }

    /// 16 slots clockwise from the front: slot 0 = front, 4 = right, 8 = behind, 12 = left.
    private func ring(_ deg: Double) -> String {
        var d = deg.truncatingRemainder(dividingBy: 360)
        if d < 0 { d += 360 }
        let slot = Int(d / 22.5) % 16
        return "[" + (0..<16).map { $0 == slot ? "●" : "·" }.joined() + "]"
    }

    private func f(_ v: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", v) }
    private func sf(_ v: Double) -> String { String(format: "%+.2f", v) }
    private func sf0(_ v: Double) -> String { String(format: "%+.0f", v) }

    private enum Layout { case mono, leftOnly, rightOnly }

    private func makeBuffer(_ samples: [Float], layout: Layout) throws -> AVAudioPCMBuffer {
        let channels: AVAudioChannelCount = (layout == .mono) ? 1 : 2
        guard let format = AVAudioFormat(standardFormatWithSampleRate: core.sampleRate, channels: channels),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let data = buffer.floatChannelData else { throw RearArcEngineError.invalidFormat }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for i in 0..<samples.count {
            switch layout {
            case .mono:
                data[0][i] = samples[i]
            case .leftOnly:
                data[0][i] = samples[i]; data[1][i] = 0
            case .rightOnly:
                data[0][i] = 0; data[1][i] = samples[i]
            }
        }
        return buffer
    }
}
