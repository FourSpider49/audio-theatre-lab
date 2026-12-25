import CoreGraphics

/// One drawable polyline of the face wireframe. Points are normalised 0...1, origin top-left,
/// in the same (mirrored, upright) orientation as the preview.
struct Polyline {
    var points: [CGPoint]
    var closed: Bool
}

/// Latest tracking geometry for the UI (the yaw value is read separately from HeadTracker).
struct TrackingSnapshot {
    var polylines: [Polyline] = []
    var pupils: [CGPoint] = []
    var faceBox: CGRect = .zero
    var imageAspect: CGFloat = 16.0 / 9.0     // width / height of the upright frame
    var hasFace = false
}
