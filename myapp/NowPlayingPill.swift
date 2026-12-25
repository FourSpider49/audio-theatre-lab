import SwiftUI

/// The glass "display" in the centre of the top bar (Apple Music's LCD): cover, title, artist, time left, and a
/// thin progress line BELOW them (so it never runs over the cover). Tap to open the full-screen player.
struct NowPlayingPill: View {
    @ObservedObject var model: PlayerModel
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(spacing: 4) {
                HStack(spacing: 10) {
                    ArtworkView(url: model.library.artworkURL(for: model.currentTrack),
                                seed: model.currentTrack?.title ?? "", size: 30, cornerRadius: 6)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.currentTrack?.title ?? "Not Playing")
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if model.currentTrack != nil {
                        Text("-" + timeString(max(model.duration - model.position, 0)))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                progressLine
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(width: 340, height: 48)
            .glassCard(cornerRadius: 12)
        }
        .buttonStyle(.plain)
    }

    private var subtitle: String {
        guard let track = model.currentTrack else { return "Spatial Remix" }
        if !track.artist.isEmpty { return track.album.isEmpty ? track.artist : "\(track.artist) — \(track.album)" }
        return model.mode == .stereo ? "Stereo" : "\(model.mode.rawValue) · \(model.selectedPreset.name)"
    }

    private var progressLine: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { _ in
            GeometryReader { geo in
                let fraction = model.duration > 0 ? min(max(model.heardTime() / model.duration, 0), 1) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(Color.accentColor.opacity(0.9)).frame(width: geo.size.width * fraction)
                }
            }
        }
        .frame(height: 3)
    }

    private func timeString(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
