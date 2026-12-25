import AVFoundation
import AudioToolbox

/// Which head-model cues are active. Used by the Cue Lab to hear what each cue contributes.
struct CueSet {
    var itdScale: Float      // 0 = no time difference between ears, 1 = Woodworth model
    var ildDepth: Float      // 0 = no level difference, 0.7 = normal
    var shadow: Float        // 0 = no head-shadow low-pass on the far ear, 1 = full
    var rear: Float          // 0 = no rear dulling, 1 = full

    static let itdOnly   = CueSet(itdScale: 1, ildDepth: 0,   shadow: 0, rear: 0)
    static let ildOnly   = CueSet(itdScale: 0, ildDepth: 0.7, shadow: 0, rear: 0)
    static let itdAndIld = CueSet(itdScale: 1, ildDepth: 0.7, shadow: 0, rear: 0)
    static let plusShadow = CueSet(itdScale: 1, ildDepth: 0.7, shadow: 1, rear: 0)
    static let full      = CueSet(itdScale: 1, ildDepth: 0.7, shadow: 1, rear: 1)
}

/// Test renderer with our OWN binaural head model, no AVAudioEnvironmentNode involved:
///   pink noise -> ITD (Woodworth delay) + ILD (level) + head-shadow low-pass + rear dulling -> plain stereo.
/// Two motions:
///   .orbit  the orb circles the head (angle from the SAMPLE counter, so it can never freeze or drift)
///   .fixed  the orb stays at a fixed place in the room; `headYawRightDegrees` (camera tracking) turns the
///           listener, so the sound appears to move the opposite way when you turn your head.
///
/// Real-time rules: the render callback does no allocation and takes no locks. Controls are plain values
/// written from the main thread and read in the callback (benign for single Bool/Float/Double writes).
final class BinauralOrbitRenderer {
    enum Motion { case orbit, fixed }

    // MARK: Controls (main thread)
    var isRunning = false
    var motion = Motion.orbit
    var lapSeconds = 8.0
    var fixedAzimuthDegrees = 0.0                  // where the orb sits in the room (0 = front, 90 = right)
    var headYawRightDegrees = 0.0                  // head turned right = positive
    var cues = CueSet.full
    var level: Float = 0.035                       // gentle (about -23 dBFS RMS)

    // MARK: Status (read from the main thread)
    private(set) var worldAzimuthDegrees = 0.0     // orb position in the room, 0...360
    private(set) var relativeAzimuthDegrees = 0.0  // orb position relative to the head, 0...360

    // MARK: Head model
    private let headRadius: Float = 0.0875          // metres
    private let speedOfSound: Float = 343
    private let maxCutoff: Float = 16_000          // ear with no shadow
    private let minCutoff: Float = 1_800           // far ear when the source is fully to one side
    private let rearCutoffAtBack: Float = 5_000    // behind the head the sound gets duller

    // MARK: State (render thread)
    private let sampleRate: Double
    private var phase = 0.0                        // orbit phase, radians
    private var headSmoothed = 0.0                 // radians
    private var rng: UInt32 = 0x1234_5678          // xorshift: real-time safe white noise
    private var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0
    private let ringSize = 1024                    // power of two
    private let ring: UnsafeMutablePointer<Float>
    private var writeIndex = 0
    private var lpL: Float = 0, lpR: Float = 0     // head-shadow filters
    private var rearL: Float = 0, rearR: Float = 0 // rear-dulling filters

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        ring = UnsafeMutablePointer<Float>.allocate(capacity: ringSize)
        ring.initialize(repeating: 0, count: ringSize)
    }

    deinit { ring.deallocate() }

    /// Start a fresh lap from the front. Call from the main thread while not running.
    func restart() {
        phase = 0
        worldAzimuthDegrees = 0
        lpL = 0; lpR = 0; rearL = 0; rearR = 0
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

    private func render(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        guard isRunning else {
            memset(left, 0, frames * MemoryLayout<Float>.size)
            memset(right, 0, frames * MemoryLayout<Float>.size)
            return
        }

        let twoPi = 2.0 * Double.pi
        let phaseStep = twoPi / (lapSeconds * sampleRate)
        let sr = Float(sampleRate)
        let mask = ringSize - 1
        let orbit = (motion == .orbit)
        let fixedRad = fixedAzimuthDegrees * Double.pi / 180.0
        let headTarget = headYawRightDegrees * Double.pi / 180.0
        let headK = 1.0 - exp(-1.0 / (0.02 * sampleRate))         // 20 ms head smoothing
        let cue = cues

        var world = orbit ? phase : fixedRad
        var rel = 0.0

        for i in 0..<frames {
            // 1. Pink noise (Paul Kellet) from xorshift white noise.
            rng ^= rng &<< 13; rng ^= rng &>> 17; rng ^= rng &<< 5
            let white = Float(Int32(bitPattern: rng)) / Float(Int32.max)
            b0 = 0.99886 * b0 + white * 0.0555179
            b1 = 0.99332 * b1 + white * 0.0750759
            b2 = 0.96900 * b2 + white * 0.1538520
            b3 = 0.86650 * b3 + white * 0.3104856
            b4 = 0.55000 * b4 + white * 0.5329522
            b5 = -0.7616 * b5 - white * 0.0168980
            let pink = (b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362) * level
            b6 = white * 0.115926

            ring[writeIndex] = pink

            // 2. Orb direction relative to the head. s: +1 = hard right, -1 = hard left. c: +1 = front.
            headSmoothed += (headTarget - headSmoothed) * headK
            if orbit {
                world = phase
                phase += phaseStep
                if phase >= twoPi { phase -= twoPi }
            }
            rel = world - headSmoothed
            let s = Float(sin(rel))
            let c = Float(cos(rel))

            // 3. ITD, Woodworth: (r/c) * (lateral + sin(lateral)); the far ear is delayed.
            let lateral = abs(asin(max(-1, min(1, s))))
            let itdSamples = (headRadius / speedOfSound) * (lateral + sin(lateral)) * sr * cue.itdScale
            let delayL = s > 0 ? itdSamples : 0
            let delayR = s < 0 ? itdSamples : 0
            let xl = readDelayed(delayL, mask: mask)
            let xr = readDelayed(delayR, mask: mask)

            // 4. ILD: constant-power pan; depth 0 = identical level in both ears.
            let angle = (s * cue.ildDepth + 1) * Float.pi / 4
            let gl = cos(angle) * 1.4142
            let gr = sin(angle) * 1.4142

            // 5. Head shadow: the far ear loses high frequencies the more the source is to the side.
            let shadowCut = maxCutoff - (maxCutoff - minCutoff) * abs(s) * cue.shadow
            let aShadow = coefficient(cutoff: shadowCut, sr: sr)
            let aFree = coefficient(cutoff: maxCutoff, sr: sr)
            let aL = s > 0 ? aShadow : aFree          // source on the right -> left ear is far
            let aR = s < 0 ? aShadow : aFree
            lpL += aL * (xl * gl - lpL)
            lpR += aR * (xr * gr - lpR)

            // 6. Rear cue: behind the head the sound is slightly duller and quieter.
            let rearAmount = max(0, -c) * cue.rear
            let aRear = coefficient(cutoff: maxCutoff - (maxCutoff - rearCutoffAtBack) * rearAmount, sr: sr)
            rearL += aRear * (lpL - rearL)
            rearR += aRear * (lpR - rearR)
            let rearGain = 1 - 0.25 * rearAmount

            left[i] = max(-1, min(1, rearL * rearGain))
            right[i] = max(-1, min(1, rearR * rearGain))

            writeIndex = (writeIndex + 1) & mask
        }

        var worldDeg = world * 180.0 / Double.pi
        worldDeg = worldDeg.truncatingRemainder(dividingBy: 360)
        worldAzimuthDegrees = worldDeg < 0 ? worldDeg + 360 : worldDeg
        var relDeg = rel * 180.0 / Double.pi
        relDeg = relDeg.truncatingRemainder(dividingBy: 360)
        relativeAzimuthDegrees = relDeg < 0 ? relDeg + 360 : relDeg
    }

    /// Fractional delay (in samples) read from the ring buffer with linear interpolation.
    @inline(__always)
    private func readDelayed(_ delay: Float, mask: Int) -> Float {
        let position = Float(writeIndex) - delay
        let whole = position.rounded(.down)
        let frac = position - whole
        let i0 = (Int(whole) + ringSize) & mask
        let i1 = (i0 + 1) & mask
        return ring[i0] * (1 - frac) + ring[i1] * frac
    }

    /// One-pole low-pass coefficient for a cutoff in Hz.
    @inline(__always)
    private func coefficient(cutoff: Float, sr: Float) -> Float {
        let k = 2 * Float.pi * cutoff / sr
        return k / (1 + k)
    }
}
