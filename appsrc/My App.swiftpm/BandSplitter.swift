import Foundation

/// Direct-form-II-transposed biquad (Double precision: stable at low cutoffs).
struct Biquad {
    enum Kind { case lowpass, highpass }

    private var b0 = 0.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var z1 = 0.0, z2 = 0.0

    init(kind: Kind, cutoff: Double, sampleRate: Double, q: Double = 0.70710678) {
        let w0 = 2.0 * Double.pi * cutoff / sampleRate
        let cosw = cos(w0)
        let alpha = sin(w0) / (2.0 * q)
        let a0 = 1.0 + alpha
        switch kind {
        case .lowpass:
            b0 = (1.0 - cosw) / 2.0 / a0
            b1 = (1.0 - cosw) / a0
        case .highpass:
            b0 = (1.0 + cosw) / 2.0 / a0
            b1 = -(1.0 + cosw) / a0
        }
        b2 = b0
        a1 = -2.0 * cosw / a0
        a2 = (1.0 - alpha) / a0
    }

    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// Linkwitz-Riley 4th order = two cascaded Butterworth biquads (low+high sum flat).
struct LR4 {
    private var s1: Biquad
    private var s2: Biquad

    init(kind: Biquad.Kind, cutoff: Double, sampleRate: Double) {
        s1 = Biquad(kind: kind, cutoff: cutoff, sampleRate: sampleRate)
        s2 = s1
    }

    mutating func process(_ x: Double) -> Double { s2.process(s1.process(x)) }
}

/// Splits a stereo chunk into: bass (mono, stays centred) + left highs + right highs.
/// Filter state persists across chunks; create a new splitter on seek / crossover change.
final class BandSplitter {
    private var bass: LR4
    private var highL: LR4
    private var highR: LR4

    init(crossoverHz: Double, sampleRate: Double) {
        bass = LR4(kind: .lowpass, cutoff: crossoverHz, sampleRate: sampleRate)
        highL = LR4(kind: .highpass, cutoff: crossoverHz, sampleRate: sampleRate)
        highR = LR4(kind: .highpass, cutoff: crossoverHz, sampleRate: sampleRate)
    }

    func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int,
                 bassOut: UnsafeMutablePointer<Float>,
                 leftOut: UnsafeMutablePointer<Float>,
                 rightOut: UnsafeMutablePointer<Float>) {
        var b = bass, hl = highL, hr = highR      // local copies are faster in the loop
        for i in 0..<frames {
            let l = Double(left[i]), r = Double(right[i])
            bassOut[i] = Float(b.process(0.5 * (l + r)))
            leftOut[i] = Float(hl.process(l))
            rightOut[i] = Float(hr.process(r))
        }
        bass = b; highL = hl; highR = hr
    }
}
