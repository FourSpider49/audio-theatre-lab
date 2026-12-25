import AVFoundation
import AudioToolbox

/// Real-time 8D / head-tracked renderer for MUSIC, built on real HRTFs and an anchored virtual room.
///
/// Input (via `ring`): 3 channels from TrackFeeder: [0] bass (kept centred), [1] left highs, [2] right highs.
/// The left and right highs are two virtual loudspeakers, each rendered by its own HRTFRoomEngine
/// (direct sound + 24 early reflections, all rotated by the head yaw). Late reverb is added downstream.
///   8D mode      : the L/R speaker pair orbits the head (angle from the sample counter + preset)
///   Spatial mode : the pair stays put at +/- offset in the room; head yaw (camera) turns the listener
///
/// Real-time rules: the callback allocates nothing; it try-locks the ring and holds it for the whole block
/// (so reset/seek can never overlap rendering) and outputs silence if the lock is taken.
final class HRTFMusicRenderer {

    // MARK: Controls (other threads; plain values, benign for single Bool/Float/Double writes)
    var isRunning = false                  // false = silence, ring contents are kept (instant pause)
    var orbitEnabled = true                // true = 8D orbit, false = fixed stage + head tracking
    var lapSeconds = 8.0
    var speedVariation = 0.25              // 0...0.9: orbit speeds up / slows down once per lap
    var stereoOffsetDegrees = 30.0         // 8D: L/R speakers sit +/- this angle around the orbit angle
    var spatialWidthDegrees = 30.0         // Spatial: the left/right tracks sit +/- this angle in front (30 = like AirPods)
    var headYawRightDegrees = 0.0          // head turned right = positive (Spatial mode)
    var roomEnabled = true                 // early reflections on/off
    var reflectionLevel: Float = 0.5
    var outputGain: Float = 0.45           // two speakers are summed: headroom (the limiter catches the rest)
    var bassGain: Float = 0.7
    var stereoMode = false                 // true = plain stereo, no spatial processing (blends smoothly)
    var stereoGain: Float = 0.7            // plain stereo level; the limiter still protects the ears
    var endOfStream = false                // set by the feeder when the file has been fully read
    /// Orbit radius in metres. The virtual room is resized so the speakers always stay inside it.
    var radius: Float = 2.0

    // MARK: Status (read from other threads)
    private(set) var drained = false       // endOfStream and the ring is empty
    private(set) var underruns = 0
    private(set) var azimuthDegrees = 0.0  // orbit angle of the speaker pair centre (0 = front, 90 = right)
    private(set) var consumedFrames = 0
    private(set) var baseTime = 0.0
    private var peakLoadPercent = 0.0      // worst render time / available time since the last read

    var trackTime: Double { baseTime + Double(consumedFrames) / sampleRate }

    let ring: AudioRing
    private let sampleRate: Double
    private let engineLeft: HRTFRoomEngine
    private let engineRight: HRTFRoomEngine
    private let limiter: LookaheadLimiter

    private let maxFrames = 4096
    private let scratch: [UnsafeMutablePointer<Float>]          // 3 channels x maxFrames copied out of the ring
    private let leftLeftEar: UnsafeMutablePointer<Float>        // one 128-sample block each
    private let leftRightEar: UnsafeMutablePointer<Float>
    private let rightLeftEar: UnsafeMutablePointer<Float>
    private let rightRightEar: UnsafeMutablePointer<Float>

    private var orbitPhase = 0.0           // radians, accumulates so live period changes never jump
    private var headSmoothed = 0.0         // radians
    private var stereoBlend = 0.0          // 0 = spatial, 1 = plain stereo; glides so switching never clicks
    private var enginesIdle = false        // the HRTF engines are skipped (and cleared) while fully in stereo

    // Every control is glided to its new value instead of jumping (150 ms; 300 ms for the orbit speed), so
    // moving a slider or choosing a preset never causes a click, a jump in position or a level step.
    private var widthSmoothed = 0.0        // radians
    private var radiusSmoothed: Float = 2.0
    private var reflectionSmoothed: Float = 0.5
    private var lapSmoothed = 8.0
    private var variationSmoothed = 0.0
    private var snapParameters = true      // after a reset: take the targets immediately, no glide

    /// Fails if the HRTF data cannot be decoded.
    init?(sampleRate: Double) {
        guard let bank = HRTFBank(sampleRate: sampleRate) else { return nil }
        self.sampleRate = sampleRate
        // Channels: bass, left highs, right highs, original left, original right. ~3 s of audio is plenty
        // (the feeder refills it every 50 ms), and half the memory of the previous 6 s ring.
        ring = AudioRing(channels: 5, capacityFrames: 1 << 17)
        engineLeft = HRTFRoomEngine(bank: bank, sampleRate: sampleRate)
        engineRight = HRTFRoomEngine(bank: bank, sampleRate: sampleRate)
        limiter = LookaheadLimiter(sampleRate: sampleRate)

        scratch = (0..<5).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
            p.initialize(repeating: 0, count: 4096)
            return p
        }
        let b = HRTFRoomEngine.blockSize
        func block() -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: b)
            p.initialize(repeating: 0, count: b)
            return p
        }
        leftLeftEar = block(); leftRightEar = block(); rightLeftEar = block(); rightRightEar = block()
        applyRoom(radius: 2.0)
    }

    deinit {
        scratch.forEach { $0.deallocate() }
        leftLeftEar.deallocate(); leftRightEar.deallocate(); rightLeftEar.deallocate(); rightRightEar.deallocate()
    }

    /// Room walls stay at least ~0.9 m beyond the speakers, so the image-source math stays valid.
    /// Called from the render thread only (with the smoothed radius), so there is a single writer.
    private func applyRoom(radius: Float) {
        var room = RoomModel()
        room.left = max(2.5, radius + 0.9)
        room.right = room.left
        room.front = max(3.0, radius + 1.2)
        room.back = max(2.5, radius + 0.9)
        engineLeft.room = room
        engineRight.room = room
    }

    /// (loudest pre-limiter peak in dBFS, deepest gain reduction in dB) since the last call.
    func takeLimiterStats() -> (peakDb: Double, reductionDb: Double) { limiter.takeStats() }

    /// Worst render time as a percentage of the time available per callback, then reset.
    func takePeakLoadPercent() -> Double {
        let v = peakLoadPercent
        peakLoadPercent = 0
        return v
    }

    /// Empty the ring and restart the orbit as if the track were at `trackTime`.
    /// Takes the ring lock, so it can never overlap a render block.
    func reset(trackTime t: Double) {
        ring.lock()
        ring.resetLocked()
        baseTime = t
        consumedFrames = 0
        orbitPhase = (2.0 * Double.pi * t / lapSeconds).truncatingRemainder(dividingBy: 2.0 * Double.pi)
        engineLeft.reset()
        engineRight.reset()
        limiter.reset()
        snapParameters = true
        drained = false
        ring.unlock()
    }

    /// A source node that pulls audio from this renderer (stereo, non-interleaved float).
    func makeNode(format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            self.render(frames: Int(frameCount), left: left, right: right)
            return noErr
        }
    }

    // MARK: Render (audio thread)

    @_optimize(speed)
    private func render(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        let bytes = MemoryLayout<Float>.size

        guard isRunning, ring.tryLock() else {
            memset(left, 0, frames * bytes)
            memset(right, 0, frames * bytes)
            if isRunning { underruns &+= 1 }            // lost the lock: one silent callback
            return
        }
        let started = DispatchTime.now().uptimeNanoseconds

        let n = min(frames, ring.availableLocked())
        let read = ring.readIndexLocked()
        let mask = ring.mask
        var produced = 0

        while produced < n {
            let m = min(maxFrames, n - produced)
            for c in 0..<5 {
                let source = ring.data[c]
                let target = scratch[c]
                for i in 0..<m { target[i] = source[(read + produced + i) & mask] }
            }
            renderSegment(frames: m, left: left + produced, right: right + produced)
            produced += m
        }

        ring.advanceLocked(by: n)
        ring.unlock()

        if n < frames {
            memset(left + n, 0, (frames - n) * bytes)
            memset(right + n, 0, (frames - n) * bytes)
            if endOfStream {
                if n == 0 { drained = true }
            } else {
                underruns &+= 1                          // the feeder fell behind
            }
        }
        consumedFrames += n

        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started)
        let budget = Double(frames) / sampleRate * 1_000_000_000
        peakLoadPercent = max(peakLoadPercent, elapsed / budget * 100)
    }

    /// Renders `m` frames (<= maxFrames) from `scratch` in blocks of 128.
    @_optimize(speed)
    private func renderSegment(frames m: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        let twoPi = 2.0 * Double.pi
        let orbit = orbitEnabled
        let headTarget = headYawRightDegrees * Double.pi / 180.0
        let widthTarget = (orbit ? stereoOffsetDegrees : spatialWidthDegrees) * Double.pi / 180.0
        let radiusTarget = radius
        let reflectionTarget = reflectionLevel
        let lapTarget = max(lapSeconds, 1)
        let variationTarget = speedVariation
        let gain = outputGain
        let bass = bassGain
        engineLeft.roomEnabled = roomEnabled
        engineRight.roomEnabled = roomEnabled

        if snapParameters {                                     // new position in the track: no glide
            widthSmoothed = widthTarget
            radiusSmoothed = radiusTarget
            reflectionSmoothed = reflectionTarget
            lapSmoothed = lapTarget
            variationSmoothed = variationTarget
            snapParameters = false
        }

        let bassIn = scratch[0]
        let fullLeft = scratch[3]
        let fullRight = scratch[4]
        let stereoTarget = stereoMode ? 1.0 : 0.0
        let stereoLevel = stereoGain
        var done = 0
        while done < m {
            let n = min(HRTFRoomEngine.blockSize, m - done)

            // Glide every control toward its target.
            let fast = 1.0 - exp(-Double(n) / (0.15 * sampleRate))
            let slow = 1.0 - exp(-Double(n) / (0.30 * sampleRate))
            widthSmoothed += (widthTarget - widthSmoothed) * fast
            radiusSmoothed += Float(fast) * (radiusTarget - radiusSmoothed)
            reflectionSmoothed += Float(fast) * (reflectionTarget - reflectionSmoothed)
            lapSmoothed += (lapTarget - lapSmoothed) * slow
            variationSmoothed += (variationTarget - variationSmoothed) * slow
            applyRoom(radius: radiusSmoothed)
            engineLeft.reflectionLevel = reflectionSmoothed
            engineRight.reflectionLevel = reflectionSmoothed

            // Spatial <-> plain stereo: the blend glides (about 200 ms), so switching never clicks.
            stereoBlend += (stereoTarget - stereoBlend) * (1.0 - exp(-Double(n) / (0.20 * sampleRate)))
            let blend = Float(stereoBlend)
            let spatialActive = blend < 0.999
            let stereoActive = blend > 0.001

            if spatialActive {
                enginesIdle = false

                // Geometry for this block (taken at its middle).
                let azL: Double
                let azR: Double
                if orbit {
                    let step = twoPi / lapSmoothed / sampleRate * Double(n)
                    let mid = orbitPhase + 0.5 * step
                    let theta = mid + variationSmoothed * sin(mid)
                    orbitPhase += step
                    if orbitPhase >= twoPi { orbitPhase -= twoPi }
                    azL = theta - widthSmoothed
                    azR = theta + widthSmoothed
                    var deg = theta * 180.0 / Double.pi
                    deg = deg.truncatingRemainder(dividingBy: 360)
                    azimuthDegrees = deg < 0 ? deg + 360 : deg
                } else {
                    azL = -widthSmoothed
                    azR = widthSmoothed
                }
                headSmoothed += (headTarget - headSmoothed) * (1.0 - exp(-Double(n) / (0.02 * sampleRate)))
                let headDegrees = Float(headSmoothed * 180.0 / Double.pi)

                let r = radiusSmoothed
                let sourceL = SIMD3<Float>(r * Float(sin(azL)), 0, -r * Float(cos(azL)))
                let sourceR = SIMD3<Float>(r * Float(sin(azR)), 0, -r * Float(cos(azR)))

                engineLeft.processBlock(input: scratch[1] + done, frames: n, source: sourceL, headYawDegrees: headDegrees,
                                        outLeft: leftLeftEar, outRight: leftRightEar)
                engineRight.processBlock(input: scratch[2] + done, frames: n, source: sourceR, headYawDegrees: headDegrees,
                                         outLeft: rightLeftEar, outRight: rightRightEar)
            } else if !enginesIdle {
                engineLeft.reset()                              // fully in stereo: stop spending CPU, start clean later
                engineRight.reset()
                enginesIdle = true
            }

            for i in 0..<n {
                var mixedLeft: Float = 0
                var mixedRight: Float = 0
                if spatialActive {
                    let b = bassIn[done + i] * bass              // bass has no direction: same in both ears
                    mixedLeft = (leftLeftEar[i] + rightLeftEar[i]) * gain + b
                    mixedRight = (leftRightEar[i] + rightRightEar[i]) * gain + b
                }
                if stereoActive {
                    let plainLeft = fullLeft[done + i] * stereoLevel
                    let plainRight = fullRight[done + i] * stereoLevel
                    mixedLeft = mixedLeft * (1 - blend) + plainLeft * blend
                    mixedRight = mixedRight * (1 - blend) + plainRight * blend
                }
                let limited = limiter.process(mixedLeft, mixedRight)    // brickwall: never clips
                left[done + i] = max(-1, min(1, limited.left))          // safety net, never reached
                right[done + i] = max(-1, min(1, limited.right))
            }
            done += n
        }
    }
}
