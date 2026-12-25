import AVFoundation
import AudioToolbox

/// Test renderer: gentle pink noise placed in a virtual room and rendered with real HRTFs (HRTFRoomEngine).
///
/// Sources:
///   one source   : a single orb (8D tests)
///   stereo pair  : TWO independent noise sources, a "left track" and a "right track", `pairOffsetDegrees`
///                  either side of the centre direction, like AirPods' virtual speakers (Spatial test)
/// Motion:
///   .orbit  the centre circles your head (angle from the sample counter)
///   .fixed  the centre stays at a fixed place in the room; `headYawRightDegrees` (camera tracking) turns the
///           listener, so the direct sound AND every reflection move the way a real source in a room would.
/// Late reverb is added downstream by an AVAudioUnitReverb (diffuse, does not rotate).
///
/// Real-time rules: no allocation, no locks in the callback. Controls are plain values written from the main
/// thread and read in the callback (benign for single Bool/Float/Double writes).
final class HRTFRoomRenderer {
    enum Motion { case orbit, fixed }

    // MARK: Controls (main thread)
    var isRunning = false
    var motion = Motion.orbit
    var lapSeconds = 8.0
    var radius: Float = 2.0                         // metres from the head
    var fixedAzimuthDegrees = 0.0                   // centre direction in the room (0 = front, 90 = right)
    var headYawRightDegrees = 0.0                   // head turned right = positive
    var roomEnabled = true                          // early reflections on/off
    var reflectionLevel: Float = 0.5
    var level: Float = 0.05                         // gentle pink noise
    var stereoPair = false                          // two sources (left/right track) instead of one
    var pairOffsetDegrees = 30.0                    // each source sits this far to its side of the centre

    // MARK: Status (read from the main thread)
    private(set) var worldAzimuthDegrees = 0.0      // centre direction in the room, 0...360
    private(set) var relativeAzimuthDegrees = 0.0   // centre direction relative to the head, 0...360

    private let engineLeft: HRTFRoomEngine          // the single source, or the left track
    private let engineRight: HRTFRoomEngine         // the right track
    private let sampleRate: Double
    private let inputLeft: UnsafeMutablePointer<Float>
    private let inputRight: UnsafeMutablePointer<Float>
    private let pairEarLeft: UnsafeMutablePointer<Float>
    private let pairEarRight: UnsafeMutablePointer<Float>
    private var phase = 0.0
    private var headSmoothed = 0.0                  // radians
    private var noiseLeft = PinkNoiseState(seed: 0x9E37_79B9)
    private var noiseRight = PinkNoiseState(seed: 0x7F4A_7C15)

    /// Fails if the HRTF data cannot be decoded.
    init?(sampleRate: Double) {
        guard let bank = HRTFBank(sampleRate: sampleRate) else { return nil }
        self.sampleRate = sampleRate
        engineLeft = HRTFRoomEngine(bank: bank, sampleRate: sampleRate)
        engineRight = HRTFRoomEngine(bank: bank, sampleRate: sampleRate)
        let b = HRTFRoomEngine.blockSize
        func block() -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: b)
            p.initialize(repeating: 0, count: b)
            return p
        }
        inputLeft = block(); inputRight = block(); pairEarLeft = block(); pairEarRight = block()
    }

    deinit {
        inputLeft.deallocate(); inputRight.deallocate(); pairEarLeft.deallocate(); pairEarRight.deallocate()
    }

    /// Start a fresh lap from the front and clear the room's history. Call while not running.
    func restart() {
        phase = 0
        engineLeft.reset()
        engineRight.reset()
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
        guard isRunning else {
            memset(left, 0, frames * MemoryLayout<Float>.size)
            memset(right, 0, frames * MemoryLayout<Float>.size)
            return
        }

        engineLeft.roomEnabled = roomEnabled
        engineRight.roomEnabled = roomEnabled
        engineLeft.reflectionLevel = reflectionLevel
        engineRight.reflectionLevel = reflectionLevel

        let twoPi = 2.0 * Double.pi
        let phaseStep = twoPi / (lapSeconds * sampleRate)           // per sample
        let orbit = (motion == .orbit)
        let fixedRad = fixedAzimuthDegrees * Double.pi / 180.0
        let headTarget = headYawRightDegrees * Double.pi / 180.0
        let pair = stereoPair
        let offset = pairOffsetDegrees * Double.pi / 180.0
        let radius = self.radius
        let level = self.level

        var worldRad = orbit ? phase : fixedRad
        var done = 0
        while done < frames {
            let n = min(HRTFRoomEngine.blockSize, frames - done)

            for i in 0..<n { inputLeft[i] = noiseLeft.next() * level }
            if pair { for i in 0..<n { inputRight[i] = noiseRight.next() * level } }

            headSmoothed += (headTarget - headSmoothed) * (1.0 - exp(-Double(n) / (0.02 * sampleRate)))
            if orbit {
                worldRad = phase + 0.5 * Double(n) * phaseStep
                phase += Double(n) * phaseStep
                if phase >= twoPi { phase -= twoPi }
            }
            let headDegrees = Float(headSmoothed * 180.0 / Double.pi)

            if pair {
                let sourceLeft = HRTFRoomRenderer.position(azimuth: worldRad - offset, radius: radius)
                let sourceRight = HRTFRoomRenderer.position(azimuth: worldRad + offset, radius: radius)
                engineLeft.processBlock(input: inputLeft, frames: n, source: sourceLeft, headYawDegrees: headDegrees,
                                        outLeft: left + done, outRight: right + done)
                engineRight.processBlock(input: inputRight, frames: n, source: sourceRight, headYawDegrees: headDegrees,
                                         outLeft: pairEarLeft, outRight: pairEarRight)
                for i in 0..<n {                                     // two sources: -3 dB each keeps the level
                    left[done + i] = (left[done + i] + pairEarLeft[i]) * 0.7071
                    right[done + i] = (right[done + i] + pairEarRight[i]) * 0.7071
                }
            } else {
                let source = HRTFRoomRenderer.position(azimuth: worldRad, radius: radius)
                engineLeft.processBlock(input: inputLeft, frames: n, source: source, headYawDegrees: headDegrees,
                                        outLeft: left + done, outRight: right + done)
            }
            done += n
        }

        for i in 0..<frames {
            left[i] = max(-1, min(1, left[i]))
            right[i] = max(-1, min(1, right[i]))
        }

        var worldDeg = (worldRad * 180.0 / Double.pi).truncatingRemainder(dividingBy: 360)
        if worldDeg < 0 { worldDeg += 360 }
        worldAzimuthDegrees = worldDeg
        var relDeg = ((worldRad - headSmoothed) * 180.0 / Double.pi).truncatingRemainder(dividingBy: 360)
        if relDeg < 0 { relDeg += 360 }
        relativeAzimuthDegrees = relDeg
    }

    @inline(__always)
    private static func position(azimuth: Double, radius: Float) -> SIMD3<Float> {
        SIMD3<Float>(radius * Float(sin(azimuth)), 0, -radius * Float(cos(azimuth)))
    }
}

/// Pink noise (Paul Kellet) from xorshift white noise. Real-time safe: no allocation.
private struct PinkNoiseState {
    private var rng: UInt32
    private var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0

    init(seed: UInt32) { rng = seed }

    @inline(__always)
    mutating func next() -> Float {
        rng ^= rng &<< 13; rng ^= rng &>> 17; rng ^= rng &<< 5
        let white = Float(Int32(bitPattern: rng)) / Float(Int32.max)
        b0 = 0.99886 * b0 + white * 0.0555179
        b1 = 0.99332 * b1 + white * 0.0750759
        b2 = 0.96900 * b2 + white * 0.1538520
        b3 = 0.86650 * b3 + white * 0.3104856
        b4 = 0.55000 * b4 + white * 0.5329522
        b5 = -0.7616 * b5 - white * 0.0168980
        let pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362
        b6 = white * 0.115926
        return pink
    }
}
