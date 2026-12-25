import SwiftUI

/// Full-screen player in the style of Apple Music: blurred cover as the background, a large cover that shrinks
/// when paused, a smooth scrub bar, transport and volume, and a lyrics button that opens synced lyrics.
struct FullPlayerView: View {
    @ObservedObject var model: PlayerModel
    let requestImport: (ImportPurpose) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showLyrics = false

    var body: some View {
        ZStack {
            background
            GeometryReader { geo in
                VStack(spacing: 0) {
                    topBar
                    if geo.size.width > 900 {
                        wideLayout(geo.size)
                    } else {
                        narrowLayout(geo.size)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { DiagnosticsLogger.shared.memory("full player opened") }
    }

    // MARK: Background and top bar

    /// A 48 px copy of the cover, scaled up and blurred: looks the same as blurring the big image, costs almost nothing.
    private var background: some View {
        Color.black
            .overlay {
                if let backdrop = model.artworkBackdrop {
                    Image(uiImage: backdrop)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .blur(radius: 30)
                        .saturation(1.5)
                        .opacity(0.85)
                } else {
                    GlassBackground()
                }
            }
            .overlay(LinearGradient(colors: [Color.black.opacity(0.10), Color.black.opacity(0.55)],
                                    startPoint: .top, endPoint: .bottom))
            .clipped()
            .ignoresSafeArea()
    }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
            .buttonStyle(.plain)
            Spacer()
            Menu {
                Picker("Mode", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                    ForEach(PlaybackMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
                Toggle("Room Reflections", isOn: Binding(get: { model.roomEnabled }, set: { model.setRoom($0) }))
                    .disabled(model.mode == .stereo)
                Divider()
                Button("Find Synced Lyrics", systemImage: "arrow.triangle.2.circlepath") { model.findSyncedLyrics() }
                Menu("Lyrics Timing", systemImage: "timer") {
                    Button("Show Lyrics Earlier (−0.5 s)") { model.shiftLyrics(by: -0.5) }
                    Button("Show Lyrics Later (+0.5 s)") { model.shiftLyrics(by: 0.5) }
                    Button("Reset Timing") { model.shiftLyrics(by: 0) }
                }
                Button("Add Lyrics File…", systemImage: "text.quote") { requestImport(.lyrics) }
                Button("Set Artwork…", systemImage: "photo") { requestImport(.artwork) }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
    }

    // MARK: Layouts

    /// Wide: the cover and controls, and the lyrics slide in beside them when the lyrics button is on.
    private func wideLayout(_ size: CGSize) -> some View {
        HStack(spacing: 56) {
            playerColumn(artSize: min(size.height * 0.46, 420))
                .frame(maxWidth: 460)
            if showLyrics {
                lyricsView
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 48)
        .padding(.vertical, 16)
        .animation(.easeInOut(duration: 0.35), value: showLyrics)
    }

    /// Narrow: the lyrics button swaps the cover for the lyrics.
    private func narrowLayout(_ size: CGSize) -> some View {
        VStack(spacing: 18) {
            if showLyrics {
                HStack(spacing: 12) {
                    ArtworkView(url: model.library.artworkURL(for: model.currentTrack),
                                seed: model.currentTrack?.title ?? "", size: 56, cornerRadius: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.currentTrack?.title ?? "Not Playing").font(.headline).lineLimit(1)
                        Text(model.currentTrack?.artistName ?? "")
                            .font(.subheadline).foregroundStyle(Color.white.opacity(0.7)).lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.horizontal, 28)
                lyricsView.padding(.horizontal, 28)
                controls.padding(.horizontal, 28)
            } else {
                playerColumn(artSize: min(size.width - 96, size.height * 0.40, 460))
                    .padding(.horizontal, 28)
            }
        }
        .padding(.bottom, 12)
        .animation(.easeInOut(duration: 0.3), value: showLyrics)
    }

    // MARK: Pieces

    private var lyricsView: some View {
        LyricsView(lyrics: model.lyrics,
                   time: { model.lyricsTime() },
                   status: model.lyricsStatus,
                   onSeek: { model.seek(to: $0) },
                   onAdd: { requestImport(.lyrics) },
                   onFind: { model.findSyncedLyrics() })
    }

    private func playerColumn(artSize: CGFloat) -> some View {
        VStack(spacing: 22) {
            Spacer(minLength: 0)
            ArtworkView(url: model.library.artworkURL(for: model.currentTrack),
                        seed: model.currentTrack?.title ?? "", size: artSize, cornerRadius: 18)
                .shadow(color: Color.black.opacity(0.45), radius: 30, y: 18)
                .scaleEffect(model.isPlaying ? 1 : 0.9)
                .animation(.spring(response: 0.5, dampingFraction: 0.7), value: model.isPlaying)

            VStack(spacing: 4) {
                Text(model.currentTrack?.title ?? "Not Playing")
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                Text(model.currentTrack?.artistName ?? "")
                    .font(.title3)
                    .foregroundStyle(Color.white.opacity(0.7))
                    .lineLimit(1)
            }

            controls
            Spacer(minLength: 0)
        }
    }

    private var controls: some View {
        VStack(spacing: 18) {
            ScrubBar(model: model)

            HStack(spacing: 22) {
                GlassIconButton(systemName: "shuffle", size: 44, dimmed: !model.shuffle) { model.shuffle.toggle() }
                GlassIconButton(systemName: "backward.fill", size: 54) { model.previous() }
                GlassIconButton(systemName: model.isPlaying ? "pause.fill" : "play.fill", size: 72) { model.togglePlay() }
                GlassIconButton(systemName: "forward.fill", size: 54) { model.next() }
                GlassIconButton(systemName: model.repeatAll ? "repeat.circle.fill" : "repeat", size: 44,
                                dimmed: !model.repeatAll) { model.repeatAll.toggle() }
            }

            HStack(spacing: 12) {
                GlassIconButton(systemName: showLyrics ? "quote.bubble.fill" : "quote.bubble", size: 44,
                                dimmed: !showLyrics && model.lyrics == nil) {
                    withAnimation(.easeInOut(duration: 0.3)) { showLyrics.toggle() }
                }
                Image(systemName: "speaker.fill").foregroundStyle(Color.white.opacity(0.6))
                SystemVolumeView().frame(height: 30)
                Image(systemName: "speaker.wave.3.fill").foregroundStyle(Color.white.opacity(0.6))
                RoutePickerView().frame(width: 34, height: 34)
            }
        }
    }
}
