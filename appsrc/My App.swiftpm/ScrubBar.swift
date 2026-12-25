import SwiftUI

/// Progress bar that moves smoothly (every frame, from the audio clock) and can be dragged to seek.
/// The old slider only moved four times a second, which looked choppy.
struct ScrubBar: View {
    @ObservedObject var model: PlayerModel
    @State private var dragFraction: Double?

    var body: some View {
        VStack(spacing: 6) {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { _ in
                bar(fraction: dragFraction ?? fraction(of: model.heardTime()))
            }
            .frame(height: 22)

            TimelineView(.animation(minimumInterval: 0.1)) { _ in
                let t = dragFraction.map { $0 * model.duration } ?? model.heardTime()
                HStack {
                    Text(format(t))
                    Spacer()
                    Text("-" + format(max(model.duration - t, 0)))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.6))
            }
        }
    }

    private func bar(fraction: Double) -> some View {
        GeometryReader { geo in
            let thickness: CGFloat = dragFraction == nil ? 6 : 12
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.25))
                Capsule().fill(Color.white).frame(width: max(thickness, geo.size.width * fraction))
            }
            .frame(height: thickness)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        model.isScrubbing = true
                        dragFraction = min(max(value.location.x / max(geo.size.width, 1), 0), 1)
                    }
                    .onEnded { value in
                        let f = min(max(value.location.x / max(geo.size.width, 1), 0), 1)
                        model.seek(to: f * model.duration)
                        dragFraction = nil
                        model.isScrubbing = false
                    })
            .animation(.easeOut(duration: 0.15), value: dragFraction == nil)
        }
    }

    private func fraction(of time: Double) -> Double {
        model.duration > 0 ? min(max(time / model.duration, 0), 1) : 0
    }

    private func format(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
