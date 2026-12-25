import Accelerate
import Foundation

/// Head-tracked binaural renderer for ONE mono source inside a virtual room (pure DSP, no audio framework).
///
///   direct sound      : HRTF of the source direction (128 taps)
///   early reflections : image-source room (24 reflections), each one rendered through the HRTF of ITS OWN
///                       direction and delayed by its path length (64 taps each)
///   (late reverb is added after this stage by an AVAudioUnitReverb: diffuse, so it does not need to rotate)
///
/// Everything is expressed in the ROOM frame and rotated by the head yaw, so when you turn your head the
/// direct sound AND every reflection move the way real ones would. That anchoring is what gives externalisation.
/// Filter/delay changes are crossfaded over one 128-sample block (about 3 ms) so head turns never click.
///
/// Real-time safe: all memory is allocated in init; processBlock allocates nothing and takes no locks.
/// Mirrors tools/hrtf_engine_reference.py, which validates the indexing and the crossfade.
final class HRTFRoomEngine {
    static let blockSize = 128

    // Controls (plain values, read once per block).
    var roomEnabled = true
    var reflectionLevel: Float = 0.5       // overall level of the early reflections
    var room = RoomModel()
    var directTaps = 128
    var reflectionTaps = 64
    /// The reflection geometry (delays, gains, directions) is recomputed every N blocks (4 = every ~12 ms);
    /// the source moves far too slowly for that to be audible, and it saves 75% of the geometry work.
    var geometryInterval = 4

    private let bank: HRTFBank
    private let sampleRate: Float
    private let ringSize = 8192            // power of two; history is stored twice so windows never wrap
    private let mask = 8191
    private let history: UnsafeMutablePointer<Float>
    private var writeIndex = 0

    private let slotCount = 1 + RoomModel.comboCount            // slot 0 = direct sound
    private let active: UnsafeMutablePointer<Bool>
    private let prevDelay: UnsafeMutablePointer<Int>
    private let prevLeft: UnsafeMutablePointer<Int>
    private let prevRight: UnsafeMutablePointer<Int>
    private let prevGain: UnsafeMutablePointer<Float>
    private let prevTaps: UnsafeMutablePointer<Int>

    private let scratchA: UnsafeMutablePointer<Float>
    private let scratchB: UnsafeMutablePointer<Float>
    private let rampUp: UnsafeMutablePointer<Float>
    private let rampDown: UnsafeMutablePointer<Float>

    private var blocksSinceGeometry = 1_000_000                  // forces a refresh on the first block
    private let cachedDelay: UnsafeMutablePointer<Int>
    private let cachedGain: UnsafeMutablePointer<Float>
    private let cachedAzimuth: UnsafeMutablePointer<Float>
    private let cachedElevation: UnsafeMutablePointer<Float>

    init(bank: HRTFBank, sampleRate: Double) {
        self.bank = bank
        self.sampleRate = Float(sampleRate)

        history = UnsafeMutablePointer<Float>.allocate(capacity: 2 * 8192)
        history.initialize(repeating: 0, count: 2 * 8192)

        let slots = 1 + RoomModel.comboCount
        active = UnsafeMutablePointer<Bool>.allocate(capacity: slots)
        active.initialize(repeating: false, count: slots)
        prevDelay = UnsafeMutablePointer<Int>.allocate(capacity: slots)
        prevDelay.initialize(repeating: 0, count: slots)
        prevLeft = UnsafeMutablePointer<Int>.allocate(capacity: slots)
        prevLeft.initialize(repeating: 0, count: slots)
        prevRight = UnsafeMutablePointer<Int>.allocate(capacity: slots)
        prevRight.initialize(repeating: 0, count: slots)
        prevGain = UnsafeMutablePointer<Float>.allocate(capacity: slots)
        prevGain.initialize(repeating: 0, count: slots)
        prevTaps = UnsafeMutablePointer<Int>.allocate(capacity: slots)
        prevTaps.initialize(repeating: 128, count: slots)

        let combos = RoomModel.comboCount
        cachedDelay = UnsafeMutablePointer<Int>.allocate(capacity: combos)
        cachedDelay.initialize(repeating: 0, count: combos)
        cachedGain = UnsafeMutablePointer<Float>.allocate(capacity: combos)
        cachedGain.initialize(repeating: 0, count: combos)
        cachedAzimuth = UnsafeMutablePointer<Float>.allocate(capacity: combos)
        cachedAzimuth.initialize(repeating: 0, count: combos)
        cachedElevation = UnsafeMutablePointer<Float>.allocate(capacity: combos)
        cachedElevation.initialize(repeating: 0, count: combos)

        let b = HRTFRoomEngine.blockSize
        scratchA = UnsafeMutablePointer<Float>.allocate(capacity: b)
        scratchA.initialize(repeating: 0, count: b)
        scratchB = UnsafeMutablePointer<Float>.allocate(capacity: b)
        scratchB.initialize(repeating: 0, count: b)
        rampUp = UnsafeMutablePointer<Float>.allocate(capacity: b)
        rampDown = UnsafeMutablePointer<Float>.allocate(capacity: b)
        for i in 0..<b {
            rampUp[i] = (Float(i) + 0.5) / Float(b)
            rampDown[i] = 1 - rampUp[i]
        }
    }

    deinit {
        history.deallocate()
        active.deallocate(); prevDelay.deallocate(); prevLeft.deallocate(); prevRight.deallocate()
        prevGain.deallocate(); prevTaps.deallocate()
        scratchA.deallocate(); scratchB.deallocate(); rampUp.deallocate(); rampDown.deallocate()
        cachedDelay.deallocate(); cachedGain.deallocate(); cachedAzimuth.deallocate(); cachedElevation.deallocate()
    }

    /// Forget all history (e.g. when a new test step starts).
    func reset() {
        history.initialize(repeating: 0, count: 2 * ringSize)
        active.initialize(repeating: false, count: slotCount)
        writeIndex = 0
        blocksSinceGeometry = geometryInterval                  // recompute the room geometry on the next block
    }

    // MARK: Processing

    /// Renders `frames` (at most blockSize) samples. `source` is in the room frame (x right, y up, z back).
    /// `headYawDegrees`: head turned right = positive. The outputs are overwritten.
    @_optimize(speed)
    func processBlock(input: UnsafePointer<Float>, frames n: Int, source: SIMD3<Float>, headYawDegrees head: Float,
                      outLeft: UnsafeMutablePointer<Float>, outRight: UnsafeMutablePointer<Float>) {
        // 1. Append the new samples to the (doubled) history.
        for i in 0..<n {
            let p = (writeIndex + i) & mask
            history[p] = input[i]
            history[p + ringSize] = input[i]
        }
        memset(outLeft, 0, n * MemoryLayout<Float>.size)
        memset(outRight, 0, n * MemoryLayout<Float>.size)

        // 2. Direct sound.
        let azimuth = atan2(source.x, -source.z) * 180 / Float.pi
        let elevation = atan2(source.y, (source.x * source.x + source.z * source.z).squareRoot()) * 180 / Float.pi
        addTap(slot: 0, delay: 0, gain: 1, azimuth: azimuth - head, elevation: elevation,
               taps: directTaps, frames: n, outLeft: outLeft, outRight: outRight)

        // 3. Early reflections (fixed slots, so each keeps its own crossfade state).
        let refresh = blocksSinceGeometry >= geometryInterval
        if refresh { blocksSinceGeometry = 0 }
        blocksSinceGeometry += 1

        for c in 0..<RoomModel.comboCount {
            let slot = c + 1
            if refresh {
                let reflection = room.reflection(combo: c, source: source)
                cachedGain[c] = reflection.gain
                cachedDelay[c] = Int((reflection.delaySeconds * sampleRate).rounded())
                cachedAzimuth[c] = reflection.azimuthDegrees
                cachedElevation[c] = reflection.elevationDegrees
            }
            let gain: Float = roomEnabled ? cachedGain[c] * reflectionLevel : 0
            if gain < 0.004 {
                fadeOut(slot: slot, frames: n, outLeft: outLeft, outRight: outRight)
            } else {
                // The head yaw is applied every block (head turns are fast); only the room geometry is cached.
                addTap(slot: slot, delay: cachedDelay[c], gain: gain,
                       azimuth: cachedAzimuth[c] - head, elevation: cachedElevation[c],
                       taps: reflectionTaps, frames: n, outLeft: outLeft, outRight: outRight)
            }
        }

        writeIndex = (writeIndex + n) & mask
    }

    // MARK: Taps

    /// y[k] = sum_j h[j] * x[k - delay - j]  for the block, via vDSP_conv on the doubled history.
    @inline(__always)
    @_optimize(speed)
    private func convolve(delay: Int, filter index: Int, taps p: Int, frames n: Int, into dst: UnsafeMutablePointer<Float>) {
        let start = (writeIndex - delay - (p - 1)) & mask
        vDSP_conv(history + start, 1, bank.filter(index, taps: p), 1, dst, 1, vDSP_Length(n), vDSP_Length(p))
    }

    @_optimize(speed)
    private func addTap(slot: Int, delay: Int, gain: Float, azimuth: Float, elevation: Float, taps p: Int,
                        frames n: Int, outLeft: UnsafeMutablePointer<Float>, outRight: UnsafeMutablePointer<Float>) {
        var (li, ri) = bank.pair(azimuth: azimuth, elevation: elevation)
        let was = active[slot]
        if was {
            // Hysteresis: a wobbling head angle must not flip between neighbouring filters.
            if li != prevLeft[slot],
               !bank.shouldSwitch(from: prevLeft[slot], to: li, azimuth: azimuth, elevation: elevation, hysteresis: 1.5) {
                li = prevLeft[slot]
            }
            if ri != prevRight[slot],
               !bank.shouldSwitch(from: prevRight[slot], to: ri, azimuth: -azimuth, elevation: elevation, hysteresis: 1.5) {
                ri = prevRight[slot]
            }
        }
        let changed = was && (prevDelay[slot] != delay || prevLeft[slot] != li || prevRight[slot] != ri
                              || prevTaps[slot] != p)
        let count = vDSP_Length(n)
        var g = gain

        for ear in 0..<2 {
            let currentIndex = ear == 0 ? li : ri
            let previousIndex = ear == 0 ? prevLeft[slot] : prevRight[slot]
            let out = ear == 0 ? outLeft : outRight

            if !was {                                           // reflection (re)appears: fade in
                convolve(delay: delay, filter: currentIndex, taps: p, frames: n, into: scratchA)
                vDSP_vmul(scratchA, 1, rampUp, 1, scratchA, 1, count)
            } else if changed {                                 // direction/delay changed: crossfade old -> new
                convolve(delay: prevDelay[slot], filter: previousIndex, taps: prevTaps[slot], frames: n, into: scratchA)
                convolve(delay: delay, filter: currentIndex, taps: p, frames: n, into: scratchB)
                vDSP_vmul(scratchA, 1, rampDown, 1, scratchA, 1, count)
                vDSP_vma(scratchB, 1, rampUp, 1, scratchA, 1, scratchA, 1, count)
            } else {
                convolve(delay: delay, filter: currentIndex, taps: p, frames: n, into: scratchA)
            }
            vDSP_vsma(scratchA, 1, &g, out, 1, out, 1, count)
        }

        active[slot] = true
        prevDelay[slot] = delay
        prevLeft[slot] = li
        prevRight[slot] = ri
        prevGain[slot] = gain
        prevTaps[slot] = p
    }

    /// A reflection that was audible last block and is now too weak/disabled: fade it out over this block.
    @_optimize(speed)
    private func fadeOut(slot: Int, frames n: Int, outLeft: UnsafeMutablePointer<Float>, outRight: UnsafeMutablePointer<Float>) {
        guard active[slot] else { return }
        let count = vDSP_Length(n)
        var g = prevGain[slot]
        for ear in 0..<2 {
            let index = ear == 0 ? prevLeft[slot] : prevRight[slot]
            let out = ear == 0 ? outLeft : outRight
            convolve(delay: prevDelay[slot], filter: index, taps: prevTaps[slot], frames: n, into: scratchA)
            vDSP_vmul(scratchA, 1, rampDown, 1, scratchA, 1, count)
            vDSP_vsma(scratchA, 1, &g, out, 1, out, 1, count)
        }
        active[slot] = false
    }
}
