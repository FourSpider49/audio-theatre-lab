import SwiftUI

/// Apple Music-style lyrics, synced to what you HEAR: the current line is bright and sharp, lines further away fade
/// and blur, it scrolls by itself (and waits a few seconds if you scroll it yourself), and tapping a line jumps to it.
/// Plain (unsynced) lyrics just scroll.
struct LyricsView: View {
    let lyrics: LyricsContent?
    let time: () -> Double                      // playhead in seconds (lyricsTime), read 20 times a second
    let status: String?                         // "Searching for synced lyrics…" etc.
    let onSeek: (Double) -> Void
    let onAdd: () -> Void
    let onFind: () -> Void
    @State private var lastUserScroll = Date.distantPast

    var body: some View {
        mainContent
            .overlay(alignment: .top) { banner }
    }

    /// Searching / result message, or a hint when the lyrics are plain (not time-synced).
    @ViewBuilder
    private var banner: some View {
        if let status {
            HStack(spacing: 8) {
                if status.hasPrefix("Searching") { ProgressView().controlSize(.small).tint(.white) }
                Text(status).font(.footnote.weight(.medium))
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassCapsule()
            .padding(.top, 4)
            .transition(.opacity)
        } else if let lyrics, !lyrics.isSynced {
            Button(action: onFind) {
                Label("Not time-synced · Find synced lyrics", systemImage: "arrow.triangle.2.circlepath")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glassCapsule()
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
    }

    private var mainContent: some View {
        Group {
            if let lyrics {
                TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { _ in
                    scroller(lyrics, current: lyrics.index(at: time()))
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "quote.bubble").font(.system(size: 40)).foregroundStyle(Color.white.opacity(0.5))
                    Text("No Lyrics").font(.title3.weight(.semibold)).foregroundStyle(Color.white.opacity(0.8))
                    Text("Add a .lrc file for synced lyrics, or a .txt file.")
                        .font(.subheadline).foregroundStyle(Color.white.opacity(0.55)).multilineTextAlignment(.center)
                    Button("Add Lyrics…", action: onAdd)
                        .buttonStyle(.bordered)
                        .tint(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func scroller(_ lyrics: LyricsContent, current: Int?) -> some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(lyrics.lines) { line in
                        row(line, lyrics: lyrics, current: current)
                    }
                }
                .padding(.vertical, 240)
                .padding(.horizontal, 8)
            }
            .simultaneousGesture(DragGesture(minimumDistance: 6).onChanged { _ in lastUserScroll = Date() })
            .onChange(of: current) { _, new in
                guard let new, Date().timeIntervalSince(lastUserScroll) > 4 else { return }
                withAnimation(.easeInOut(duration: 0.55)) { proxy.scrollTo(new, anchor: UnitPoint(x: 0.5, y: 0.32)) }
            }
            .mask(
                LinearGradient(stops: [.init(color: .clear, location: 0),
                                       .init(color: .black, location: 0.10),
                                       .init(color: .black, location: 0.90),
                                       .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom))
        }
    }

    private func row(_ line: LyricLine, lyrics: LyricsContent, current: Int?) -> some View {
        let isCurrent = !lyrics.isSynced || line.id == current
        let distance = lyrics.isSynced ? abs(line.id - (current ?? -1)) : 0
        return Text(line.text.isEmpty ? "•••" : line.text)
            .font(.system(size: 32, weight: .bold, design: .rounded))
            .foregroundStyle(Color.white.opacity(isCurrent ? 1 : max(0.18, 0.42 - Double(distance) * 0.05)))
            .blur(radius: isCurrent ? 0 : min(Double(distance) * 0.7, 2.5))
            .scaleEffect(isCurrent ? 1 : 0.96, anchor: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.easeOut(duration: 0.3), value: isCurrent)
            .contentShape(Rectangle())
            .onTapGesture { if let t = line.time { onSeek(t) } }
            .id(line.id)
    }
}
