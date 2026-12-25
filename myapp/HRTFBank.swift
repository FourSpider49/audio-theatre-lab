import Foundation

/// Real HRTF filters (MIT KEMAR, see HRTFData) ready for fast convolution.
/// Convention: azimuth 0 = front, +90 = right, 180 = behind, 270 = left; elevation +up.
/// Only the left ear is stored: the right ear at azimuth a is the left ear at -a (the set is mirror-symmetric).
final class HRTFBank {
    static let taps = HRTFData.taps                    // 128
    static let azimuthCells = 72                       // 5 degree lookup grid
    static let elevationCells = 21                     // -40 ... +60 in 5 degree steps

    let count: Int
    /// filters[i * taps + j] = h_i[taps - 1 - j]  (reversed, as vDSP_conv wants for convolution).
    /// The first P taps of h_i are the LAST P entries of that row.
    private let filters: UnsafeMutablePointer<Float>
    private let grid: UnsafeMutablePointer<Int32>      // [elevationCell * 72 + azimuthCell] -> nearest stored index
    private let directions: UnsafeMutablePointer<SIMD3<Float>>   // unit vector of every stored direction

    /// - Parameter sampleRate: engine rate. The 44.1 kHz data is resampled (cubic) if it differs.
    init?(sampleRate: Double) {
        let n = HRTFData.count
        let t = HRTFData.taps
        guard let data = Data(base64Encoded: HRTFData.base64, options: .ignoreUnknownCharacters),
              data.count == n * t * MemoryLayout<Int16>.size else { return nil }

        let rev = UnsafeMutablePointer<Float>.allocate(capacity: n * t)
        let ratio = HRTFData.sampleRate / sampleRate           // source samples per output sample
        var source = [Float](repeating: 0, count: t)

        data.withUnsafeBytes { raw in
            for i in 0..<n {
                for j in 0..<t {
                    let v = raw.loadUnaligned(fromByteOffset: (i * t + j) * 2, as: Int16.self)
                    source[j] = Float(Int16(littleEndian: v)) / HRTFData.scale
                }
                for j in 0..<t {
                    var value: Float
                    if abs(ratio - 1) < 1e-4 {
                        value = source[j]
                    } else {
                        // Catmull-Rom cubic interpolation at the source position of output sample j.
                        let pos = Double(j) * ratio
                        let k = Int(pos.rounded(.down))
                        let f = Float(pos - Double(k))
                        func s(_ x: Int) -> Float { (x >= 0 && x < t) ? source[x] : 0 }
                        let p0 = s(k - 1), p1 = s(k), p2 = s(k + 1), p3 = s(k + 2)
                        value = 0.5 * ((2 * p1) + (-p0 + p2) * f
                                       + (2 * p0 - 5 * p1 + 4 * p2 - p3) * f * f
                                       + (-p0 + 3 * p1 - 3 * p2 + p3) * f * f * f)
                    }
                    rev[i * t + (t - 1 - j)] = value
                }
            }
        }

        // Nearest stored direction for every 5-degree cell.
        func unit(_ azimuth: Float, _ elevation: Float) -> SIMD3<Float> {
            let a = azimuth * Float.pi / 180, e = elevation * Float.pi / 180
            return SIMD3<Float>(sin(a) * cos(e), sin(e), -cos(a) * cos(e))
        }
        let positions = (0..<n).map { unit(Float(HRTFData.azimuths[$0]), Float(HRTFData.elevations[$0])) }
        let dir = UnsafeMutablePointer<SIMD3<Float>>.allocate(capacity: n)
        for k in 0..<n { (dir + k).initialize(to: positions[k]) }
        let cells = HRTFBank.azimuthCells * HRTFBank.elevationCells
        let g = UnsafeMutablePointer<Int32>.allocate(capacity: cells)
        for j in 0..<HRTFBank.elevationCells {
            for i in 0..<HRTFBank.azimuthCells {
                let u = unit(5 * Float(i), -40 + 5 * Float(j))
                var best = 0
                var bestDot: Float = -2
                for k in 0..<n {
                    let d = (positions[k] * u).sum()
                    if d > bestDot { bestDot = d; best = k }
                }
                g[j * HRTFBank.azimuthCells + i] = Int32(best)
            }
        }

        count = n
        filters = rev
        grid = g
        directions = dir
    }

    deinit {
        filters.deallocate()
        grid.deallocate()
        directions.deallocate()
    }

    private static func unitVector(_ azimuth: Float, _ elevation: Float) -> SIMD3<Float> {
        let a = azimuth * Float.pi / 180, e = elevation * Float.pi / 180
        return SIMD3<Float>(sin(a) * cos(e), sin(e), -cos(a) * cos(e))
    }

    /// Hysteresis for filter switching: move from `old` to `new` only if `new` is more than `hysteresis` degrees
    /// closer to the requested direction. A head angle that wobbles around a cell boundary then stays put,
    /// instead of flipping between two filters (every flip is a crossfade).
    @inline(__always)
    @_optimize(speed)
    func shouldSwitch(from old: Int, to new: Int, azimuth: Float, elevation: Float, hysteresis: Float) -> Bool {
        let u = HRTFBank.unitVector(azimuth, elevation)
        let dotOld = min(1, max(-1, (directions[old] * u).sum()))
        let dotNew = min(1, max(-1, (directions[new] * u).sum()))
        return (acos(dotOld) - acos(dotNew)) * 180 / Float.pi > hysteresis
    }

    /// Index of the stored HRIR nearest to a direction.
    @inline(__always)
    @_optimize(speed)
    func index(azimuth: Float, elevation: Float) -> Int {
        var a = azimuth.truncatingRemainder(dividingBy: 360)
        if a < 0 { a += 360 }
        let i = Int((a + 2.5) / 5) % HRTFBank.azimuthCells
        let e = min(max(elevation, -40), 60)
        let j = min(max(Int((e + 40 + 2.5) / 5), 0), HRTFBank.elevationCells - 1)
        return Int(grid[j * HRTFBank.azimuthCells + i])
    }

    /// Filter indices for (left ear, right ear). The right ear uses the left-ear data at the mirrored azimuth.
    @inline(__always)
    @_optimize(speed)
    func pair(azimuth: Float, elevation: Float) -> (left: Int, right: Int) {
        (index(azimuth: azimuth, elevation: elevation), index(azimuth: -azimuth, elevation: elevation))
    }

    /// Reversed filter for the first `taps` taps of HRIR `index` (pass to vDSP_conv with stride 1).
    @inline(__always)
    @_optimize(speed)
    func filter(_ index: Int, taps p: Int) -> UnsafePointer<Float> {
        UnsafePointer(filters + index * HRTFData.taps + (HRTFData.taps - p))
    }
}
