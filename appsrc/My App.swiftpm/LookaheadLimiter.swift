import Foundation

/// Brickwall look-ahead limiter. Replaces hard clipping (which makes loud music crackle, and which Bluetooth AAC
/// encoders also turn into crackle). Mirrors tools/limiter_reference.py, which verifies it:
///   - the output never exceeds `ceiling` (no overshoot),
///   - audio below the ceiling passes through untouched (just delayed by `lookahead` samples),
///   - the gain ramps down BEFORE a peak arrives and recovers slowly, so there is no clicking or pumping.
/// Real-time safe: all memory is allocated in init, no locks.
final class LookaheadLimiter {
    private let lookahead: Int
    private let ceiling: Float
    private let releaseCoefficient: Float

    private let delayLeft: UnsafeMutablePointer<Float>
    private let delayRight: UnsafeMutablePointer<Float>
    private let requirements: UnsafeMutablePointer<Float>     // gain each of the last lookahead+1 samples needs
    private let minima: UnsafeMutablePointer<Float>           // sliding minimum of those, last `lookahead` values
    private var delayPosition = 0
    private var requirementPosition = 0
    private var minimaPosition = 0
    private var minimaSum: Float
    private var gain: Float = 1

    // Statistics since the last takeStats() (read from another thread; benign).
    private var peak: Float = 0
    private var lowestGain: Float = 1

    /// - Parameter ceiling: 0.7 = -3 dBFS, which also leaves room for the Bluetooth AAC encoder.
    init(sampleRate: Double, ceiling: Float = 0.7, lookahead: Int = 64, releaseMilliseconds: Double = 60) {
        self.lookahead = lookahead
        self.ceiling = ceiling
        self.releaseCoefficient = Float(1.0 - exp(-1.0 / (releaseMilliseconds / 1000.0 * sampleRate)))

        delayLeft = UnsafeMutablePointer<Float>.allocate(capacity: lookahead)
        delayRight = UnsafeMutablePointer<Float>.allocate(capacity: lookahead)
        requirements = UnsafeMutablePointer<Float>.allocate(capacity: lookahead + 1)
        minima = UnsafeMutablePointer<Float>.allocate(capacity: lookahead)
        minimaSum = Float(lookahead)
        reset()
    }

    deinit {
        delayLeft.deallocate(); delayRight.deallocate(); requirements.deallocate(); minima.deallocate()
    }

    /// Clear all state (new track position): no audio from before the seek leaks through.
    func reset() {
        delayLeft.initialize(repeating: 0, count: lookahead)
        delayRight.initialize(repeating: 0, count: lookahead)
        requirements.initialize(repeating: 1, count: lookahead + 1)
        minima.initialize(repeating: 1, count: lookahead)
        delayPosition = 0
        requirementPosition = 0
        minimaPosition = 0
        minimaSum = Float(lookahead)
        gain = 1
    }

    /// One stereo sample in, one (delayed, limited) stereo sample out.
    @_optimize(speed)
    func process(_ left: Float, _ right: Float) -> (left: Float, right: Float) {
        let level = max(abs(left), abs(right))
        if level > peak { peak = level }
        let required: Float = level > ceiling ? ceiling / level : 1

        // Sliding minimum of the last lookahead+1 requirements (this one included).
        requirements[requirementPosition] = required
        requirementPosition += 1
        if requirementPosition > lookahead { requirementPosition = 0 }
        var minimum = required
        for i in 0...lookahead { minimum = min(minimum, requirements[i]) }

        // Boxcar average of the last `lookahead` minima: ramps the gain down before the peak arrives.
        minimaSum += minimum - minima[minimaPosition]
        minima[minimaPosition] = minimum
        minimaPosition += 1
        if minimaPosition >= lookahead { minimaPosition = 0 }
        let smooth = minimaSum / Float(lookahead)

        // Attack is already smooth; release slowly.
        gain = min(smooth, gain + (1 - gain) * releaseCoefficient)
        if gain < lowestGain { lowestGain = gain }

        // Audio delayed by `lookahead` samples, so the gain was lowered in time for its peak.
        let outLeft = delayLeft[delayPosition]
        let outRight = delayRight[delayPosition]
        delayLeft[delayPosition] = left
        delayRight[delayPosition] = right
        delayPosition += 1
        if delayPosition >= lookahead { delayPosition = 0 }
        return (outLeft * gain, outRight * gain)
    }

    /// (loudest input peak in dBFS, deepest gain reduction in dB) since the last call.
    func takeStats() -> (peakDb: Double, reductionDb: Double) {
        let p = Double(max(peak, 1e-6)), g = Double(max(lowestGain, 1e-6))
        peak = 0
        lowestGain = 1
        return (20 * log10(p), -20 * log10(g))
    }
}
