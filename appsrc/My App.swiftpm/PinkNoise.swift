import Foundation

/// Gentle test signal: seamless looping pink noise (Paul Kellet's filter on white noise).
enum PinkNoise {
    /// - Returns: `seconds` of mono samples, DC removed, peak-normalised to `peak`.
    ///   The loop seam is hidden with an equal-power crossfade, so there is no click at the repeat.
    static func loop(sampleRate: Double, seconds: Double = 4, crossfade: Double = 0.25, peak: Float = 0.25) -> [Float] {
        let loopFrames = Int(sampleRate * seconds)
        let fadeFrames = Int(sampleRate * crossfade)
        let total = loopFrames + fadeFrames

        var raw = [Float](repeating: 0, count: total)
        var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0
        for i in 0..<total {
            let white = Float.random(in: -1...1)
            b0 = 0.99886 * b0 + white * 0.0555179
            b1 = 0.99332 * b1 + white * 0.0750759
            b2 = 0.96900 * b2 + white * 0.1538520
            b3 = 0.86650 * b3 + white * 0.3104856
            b4 = 0.55000 * b4 + white * 0.5329522
            b5 = -0.7616 * b5 - white * 0.0168980
            raw[i] = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362
            b6 = white * 0.115926
        }

        // Seamless loop: the first `fadeFrames` blend the extra tail into the head.
        var out = [Float](repeating: 0, count: loopFrames)
        for i in 0..<loopFrames {
            if i < fadeFrames {
                let w = Float(i) / Float(fadeFrames) * Float.pi / 2
                out[i] = raw[i] * sin(w) + raw[loopFrames + i] * cos(w)
            } else {
                out[i] = raw[i]
            }
        }

        let mean = out.reduce(0, +) / Float(loopFrames)
        var maxAbs: Float = 1e-6
        for i in 0..<loopFrames { out[i] -= mean; maxAbs = max(maxAbs, abs(out[i])) }
        let gain = peak / maxAbs
        for i in 0..<loopFrames { out[i] *= gain }
        return out
    }
}
