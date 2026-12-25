import SwiftUI
import AVFoundation

/// Eyes and nose drawn over the camera image (normalised points, same orientation as the preview).
struct WireframeCanvas: View {
    let snapshot: TrackingSnapshot
    var lineColor: Color = .white

    var body: some View {
        Canvas { context, size in
            for line in snapshot.polylines {
                var path = Path()
                for (i, p) in line.points.enumerated() {
                    let pt = CGPoint(x: p.x * size.width, y: p.y * size.height)
                    if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                }
                if line.closed { path.closeSubpath() }
                context.stroke(path, with: .color(lineColor.opacity(0.9)), lineWidth: 1.4)
            }
            for p in snapshot.pupils {
                let c = CGPoint(x: p.x * size.width, y: p.y * size.height)
                context.fill(Path(ellipseIn: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5)),
                             with: .color(lineColor))
            }
        }
    }
}

/// Small live window: camera image + eyes/nose wireframe + yaw readout and bar.
struct TrackingWindow: View {
    let tracker: HeadTracker

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in
            let snap = tracker.currentSnapshot()
            let yaw = tracker.headYawDegrees()

            ZStack {
                CameraPreview(layer: tracker.capture.previewLayer)
                WireframeCanvas(snapshot: snap, lineColor: .green)

                Canvas { context, size in
                    // Yaw bar along the bottom: centre tick + dot (right of centre = turned right).
                    let y = size.height - 8
                    var bar = Path()
                    bar.move(to: CGPoint(x: 10, y: y))
                    bar.addLine(to: CGPoint(x: size.width - 10, y: y))
                    context.stroke(bar, with: .color(.white.opacity(0.5)), lineWidth: 2)
                    let dotX = size.width / 2 + CGFloat(yaw / 90.0) * (size.width / 2 - 10)
                    context.fill(Path(ellipseIn: CGRect(x: dotX - 5, y: y - 5, width: 10, height: 10)),
                                 with: .color(snap.hasFace ? .orange : .red))
                }

                VStack {
                    HStack {
                        Text(snap.hasFace ? String(format: "yaw %+.0f°", yaw) : "NO FACE")
                            .font(.caption2.monospacedDigit().bold())
                            .foregroundStyle(snap.hasFace ? Color.green : Color.red)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.6), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(5)
            }
            .aspectRatio(snap.imageAspect, contentMode: .fit)
        }
        .frame(width: 200)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.35), lineWidth: 1))
        .shadow(radius: 6)
    }
}

/// Hosts the capture session's preview layer.
struct CameraPreview: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    func makeUIView(context: Context) -> Host {
        let v = Host()
        v.backgroundColor = .black
        v.hosted = layer
        v.layer.addSublayer(layer)
        return v
    }

    func updateUIView(_ uiView: Host, context: Context) {}

    final class Host: UIView {
        var hosted: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            hosted?.frame = bounds
        }
    }
}
