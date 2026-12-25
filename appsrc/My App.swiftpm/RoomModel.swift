import Foundation

/// One early reflection, as seen from the listener (room frame: 0 = front, +90 = right).
struct Reflection {
    var delaySeconds: Float        // extra delay versus the direct sound
    var gain: Float                // amplitude relative to the direct sound (distance + wall absorption)
    var azimuthDegrees: Float
    var elevationDegrees: Float
}

/// Shoebox room, image-source method. The listener sits at the origin (ear height).
/// Coordinates: x = right, y = up, z = backwards (the listener faces -z).
/// Reflections are generated up to order 2 (24 of them) in a FIXED order, so a given reflection keeps the
/// same slot as the source moves (the engine crossfades per slot).
struct RoomModel {
    // Distances from the listener to each wall, in metres.
    var left: Float = 2.5, right: Float = 2.5, front: Float = 3.0, back: Float = 2.5
    var floor: Float = 1.2, ceiling: Float = 1.5
    // Amplitude kept per bounce on each wall (1 = perfect mirror).
    var rhoLeft: Float = 0.75, rhoRight: Float = 0.75, rhoFront: Float = 0.75, rhoBack: Float = 0.75
    var rhoFloor: Float = 0.55, rhoCeiling: Float = 0.80

    var minGain: Float = 0.03
    var maxDelaySeconds: Float = 0.045
    let speedOfSound: Float = 343

    static let combos: [(kx: Int, ky: Int, kz: Int, order: Int)] = {
        func count(_ k: Int) -> Int { k == 0 ? 0 : (k <= 2 ? 1 : 2) }
        var list: [(kx: Int, ky: Int, kz: Int, order: Int)] = []
        for kx in 0..<5 { for ky in 0..<5 { for kz in 0..<5 {
            let order = count(kx) + count(ky) + count(kz)
            if order >= 1 && order <= 2 { list.append((kx, ky, kz, order)) }
        } } }
        return list
    }()
    static var comboCount: Int { combos.count }

    /// Image option k along one axis: (bounces, image position, gain).
    @inline(__always)
    @_optimize(speed)
    private func option(_ k: Int, low: Float, high: Float, rhoLow: Float, rhoHigh: Float, s: Float)
        -> (count: Int, position: Float, gain: Float) {
        let width = low + high
        switch k {
        case 0:  return (0, s, 1)
        case 1:  return (1, -2 * low - s, rhoLow)
        case 2:  return (1, 2 * high - s, rhoHigh)
        case 3:  return (2, s + 2 * width, rhoLow * rhoHigh)
        default: return (2, s - 2 * width, rhoLow * rhoHigh)
        }
    }

    /// Reflection number `combo` (0 ..< comboCount) for a source position. `gain` is 0 when it is too weak/late.
    @_optimize(speed)
    func reflection(combo c: Int, source s: SIMD3<Float>) -> Reflection {
        let combo = RoomModel.combos[c]
        let ox = option(combo.kx, low: left, high: right, rhoLow: rhoLeft, rhoHigh: rhoRight, s: s.x)
        let oy = option(combo.ky, low: floor, high: ceiling, rhoLow: rhoFloor, rhoHigh: rhoCeiling, s: s.y)
        let oz = option(combo.kz, low: front, high: back, rhoLow: rhoFront, rhoHigh: rhoBack, s: s.z)

        let direct = max((s.x * s.x + s.y * s.y + s.z * s.z).squareRoot(), 0.3)
        let d = max((ox.position * ox.position + oy.position * oy.position + oz.position * oz.position).squareRoot(), 0.3)
        let gain = ox.gain * oy.gain * oz.gain * direct / d
        let delay = (d - direct) / speedOfSound

        if gain < minGain || delay > maxDelaySeconds || delay < 0 {
            return Reflection(delaySeconds: 0, gain: 0, azimuthDegrees: 0, elevationDegrees: 0)
        }
        let azimuth = atan2(ox.position, -oz.position) * 180 / Float.pi
        let horizontal = (ox.position * ox.position + oz.position * oz.position).squareRoot()
        let elevation = atan2(oy.position, horizontal) * 180 / Float.pi
        return Reflection(delaySeconds: delay, gain: gain, azimuthDegrees: azimuth, elevationDegrees: elevation)
    }
}
