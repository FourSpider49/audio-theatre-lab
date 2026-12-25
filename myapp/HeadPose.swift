import AVFoundation

/// Spatial mode: the "virtual speakers" stay fixed in the room; your head yaw rotates the listener.
final class HeadPose: PoseProvider {
    private let tracker: HeadTracker

    init(tracker: HeadTracker) { self.tracker = tracker }

    func pose(trackTime: Double, preset: Preset) -> SpatialPose {
        let r = Double(preset.radius)
        let offset = preset.stereoOffsetDegrees * Double.pi / 180.0
        func point(_ angle: Double) -> AVAudio3DPoint {
            AVAudio3DPoint(x: Float(r * sin(angle)), y: 0, z: Float(-r * cos(angle)))
        }
        // Turning the head right = clockwise from above = negative listener yaw.
        return SpatialPose(bass: point(0),
                           left: point(-offset),
                           right: point(offset),
                           listenerYawDegrees: Float(-tracker.headYawDegrees()))
    }
}
