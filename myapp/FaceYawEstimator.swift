import Vision
import CoreVideo

struct FaceResult {
    var yawRatioDegrees: Double?     // from nose-vs-pupils geometry (right turn = positive on the mirrored image)
    var yawVisionDegrees: Double?    // Vision's own coarse estimate (logged for comparison only)
    var verticalRatio: Double?       // nose height below the eye line, in eye-distance units (changes when nodding)
    var polylines: [Polyline]
    var pupils: [CGPoint]
    var faceBox: CGRect
}

/// Vision face landmarks -> wireframe + yaw angle. Stateless apart from the request handler.
final class FaceYawEstimator {
    private let handler = VNSequenceRequestHandler()
    private let request = VNDetectFaceLandmarksRequest()

    /// nose-tip protrusion / inter-pupil distance. tan(yaw) = offsetRatio / noseDepthRatio.
    var noseDepthRatio = 0.5

    func process(_ pixelBuffer: CVPixelBuffer) -> FaceResult? {
        do {
            try handler.perform([request], on: pixelBuffer, orientation: .up)
        } catch {
            DiagnosticsLogger.shared.count("CAM.vision_errors")
            return nil
        }
        guard let faces = request.results, !faces.isEmpty else { return nil }
        let face = faces.max { a, b in
            a.boundingBox.width * a.boundingBox.height < b.boundingBox.width * b.boundingBox.height
        }!

        let w = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let h = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        let size = CGSize(width: w, height: h)
        let lm = face.landmarks

        // Vision gives points with origin bottom-left; the UI wants top-left, normalised.
        func norm(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            guard let region else { return [] }
            return region.pointsInImage(imageSize: size).map { CGPoint(x: $0.x / w, y: 1 - $0.y / h) }
        }

        var lines: [Polyline] = []
        func add(_ region: VNFaceLandmarkRegion2D?, closed: Bool) {
            let p = norm(region)
            if p.count > 1 { lines.append(Polyline(points: p, closed: closed)) }
        }
        // Only what the head angle needs (and what is drawn): the eyes and the nose.
        add(lm?.leftEye, closed: true)
        add(lm?.rightEye, closed: true)
        add(lm?.noseCrest, closed: false)
        add(lm?.nose, closed: false)

        let pupils = norm(lm?.leftPupil) + norm(lm?.rightPupil)

        // Yaw from geometry: nose offset along the eye line, relative to pupil distance.
        var ratioYaw: Double?
        var verticalRatio: Double?
        let nose = norm(lm?.nose)
        if pupils.count == 2, !nose.isEmpty {
            let a = CGPoint(x: pupils[0].x * w, y: pupils[0].y * h)
            let b = CGPoint(x: pupils[1].x * w, y: pupils[1].y * h)
            let (p1, p2) = a.x <= b.x ? (a, b) : (b, a)
            let dx = p2.x - p1.x, dy = p2.y - p1.y
            let d = (dx * dx + dy * dy).squareRoot()
            if d > 4 {
                let ux = dx / d, uy = dy / d
                let mid = CGPoint(x: (p1.x + p2.x) / 2, y: (p1.y + p2.y) / 2)
                let nx = nose.map { $0.x }.reduce(0, +) / CGFloat(nose.count) * w
                let ny = nose.map { $0.y }.reduce(0, +) / CGFloat(nose.count) * h
                let offset = (nx - mid.x) * ux + (ny - mid.y) * uy
                let ratio = Double(offset / d)
                let yaw = atan(ratio / noseDepthRatio) * 180.0 / Double.pi
                ratioYaw = max(-85, min(85, yaw))
                // Component of the nose offset PERPENDICULAR to the eye line (image y points down).
                let perpendicular = -(nx - mid.x) * uy + (ny - mid.y) * ux
                verticalRatio = Double(perpendicular / d)
            }
        }

        let box = face.boundingBox
        return FaceResult(
            yawRatioDegrees: ratioYaw,
            yawVisionDegrees: face.yaw.map { $0.doubleValue * 180.0 / Double.pi },
            verticalRatio: verticalRatio,
            polylines: lines,
            pupils: pupils,
            faceBox: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
    }
}
