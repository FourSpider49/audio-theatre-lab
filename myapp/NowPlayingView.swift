import SwiftUI

/// Album disc, title, progress and transport controls.
struct NowPlayingView: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack(spacing: 20) {
            AlbumDisc(isPlaying: model.isPlaying)
                .frame(width: 170, height: 170)

            VStack(spacing: 4) {
                Text(model.currentTrack?.title ?? "Nothing playing")
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            progress
            controls

            Picker("Mode", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                ForEach(PlaybackMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            if let error = model.errorText {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .glassCard()
    }

    private var subtitle: String {
        guard let track = model.currentTrack else { return "Add music to begin" }
        return track.artist.isEmpty ? "8D · \(model.selectedPreset.name)" : track.artist
    }

    private var progress: some View {
        VStack(spacing: 6) {
            Slider(value: $model.position,
                   in: 0...max(model.duration, 1),
                   onEditingChanged: { editing in
                       model.isScrubbing = editing
                       if !editing { model.seek(to: model.position) }
                   })
                .tint(.white)
            HStack {
                Text(timeString(model.position))
                Spacer()
                Text(timeString(model.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var controls: some View {
        HStack(spacing: 22) {
            GlassIconButton(systemName: model.repeatAll ? "repeat.circle.fill" : "repeat",
                            size: 46, dimmed: !model.repeatAll) { model.repeatAll.toggle() }
            GlassIconButton(systemName: "backward.fill", size: 56) { model.previous() }
            GlassIconButton(systemName: model.isPlaying ? "pause.fill" : "play.fill", size: 76) { model.togglePlay() }
            GlassIconButton(systemName: "forward.fill", size: 56) { model.next() }
            Color.clear.frame(width: 46, height: 46)            // balances the repeat button
        }
    }

    private func timeString(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Decorative disc that breathes while music plays.
private struct AlbumDisc: View {
    let isPlaying: Bool
    @State private var pulse = false

    var body: some View {
        ZStack {
            Circle().fill(AngularGradient(colors: [Color(red: 0.35, green: 0.50, blue: 1.00),
                                                   Color(red: 0.75, green: 0.35, blue: 0.95),
                                                   Color(red: 0.10, green: 0.80, blue: 0.75),
                                                   Color(red: 0.35, green: 0.50, blue: 1.00)],
                                          center: .center))
            Circle().fill(Color.black.opacity(0.45)).padding(38)
            Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
            Circle().fill(Color.white.opacity(0.92)).frame(width: 14, height: 14)
        }
        .scaleEffect(pulse ? 1.035 : 1.0)
        .shadow(color: Color.black.opacity(0.35), radius: pulse ? 30 : 18, y: 10)
        .animation(isPlaying ? .easeInOut(duration: 1.6).repeatForever(autoreverses: true) : .easeOut(duration: 0.4),
                   value: pulse)
        .onAppear { pulse = isPlaying }
        .onChange(of: isPlaying) { _, playing in pulse = playing }
    }
}
