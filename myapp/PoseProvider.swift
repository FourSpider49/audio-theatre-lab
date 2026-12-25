import AVFoundation

/// Where everything is at one instant. Coordinates: x = right, y = up, -z = straight ahead.
struct SpatialPose {
    var bass: AVAudio3DPoint
    var left: AVAudio3DPoint
    var right: AVAudio3DPoint
    var listenerYawDegrees: Float = 0     // used later by head-tracked Spatial mode
}

/// 8D and Spatial differ ONLY in which provider is plugged into the control loop.
protocol PoseProvider: AnyObject {
    func pose(trackTime: Double, preset: Preset) -> SpatialPose
}

/// 8D: sources orbit the listener, driven purely by track time (deterministic, seek-safe).
final class OrbitPose: PoseProvider {
    func pose(trackTime t: Double, preset p: Preset) -> SpatialPose {
        let w = 2.0 * Double.pi / p.period
        // Angle with once-per-lap speed variation: d(theta)/dt = w * (1 + e*cos(wt)), monotonic for e < 1.
        let theta = w * t + p.speedVariation * sin(w * t)
        let offset = p.stereoOffsetDegrees * Double.pi / 180.0
        let r = Double(p.radius)
        let wobble = Double(p.heightWobble)
        let wobbleW = 2.0 * Double.pi / p.wobblePeriod

        func point(_ angle: Double, _ y: Double) -> AVAudio3DPoint {
            AVAudio3DPoint(x: Float(r * sin(angle)), y: Float(y), z: Float(-r * cos(angle)))
        }
        return SpatialPose(
            bass: AVAudio3DPoint(x: 0, y: 0, z: Float(-r)),           // bass stays front-centre
            left: point(theta - offset, wobble * sin(wobbleW * t)),
            right: point(theta + offset, wobble * sin(wobbleW * t + 1.0)))
    }
}
