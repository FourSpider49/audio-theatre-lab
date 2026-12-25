import SwiftUI

/// All songs, in the order they were added.
struct SongsView: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var library: MusicLibrary
    let search: String

    private var filtered: [Track] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return library.tracks }
        return library.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.artist.localizedCaseInsensitiveContains(q)
                || $0.album.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        List {
            ForEach(filtered) { track in
                Button { model.open(track, in: filtered) } label: {
                    SongRow(track: track, library: library,
                            isCurrent: model.currentTrack?.id == track.id, isPlaying: model.isPlaying)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Play", systemImage: "play.fill") { model.open(track, in: filtered) }
                    Button("Remove from Library", systemImage: "trash", role: .destructive) { model.remove(track) }
                }
                .swipeActions {
                    Button(role: .destructive) { model.remove(track) } label: { Label("Remove", systemImage: "trash") }
                }
            }
        }
        .listStyle(.plain)
        .overlay { if library.tracks.isEmpty { EmptyLibraryView() } }
        .navigationTitle("Songs")
    }
}

struct SongRow: View {
    let track: Track
    let library: MusicLibrary
    let isCurrent: Bool
    let isPlaying: Bool

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                ArtworkView(url: library.artworkURL(for: track), seed: track.title, size: 44, cornerRadius: 6)
                if isCurrent {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.black.opacity(0.4))
                    Image(systemName: isPlaying ? "waveform" : "pause.fill")
                        .foregroundStyle(Color.white)
                        .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                }
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                    .lineLimit(1)
                Text(track.album.isEmpty ? track.artistName : "\(track.artistName) — \(track.album)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(track.durationText).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct EmptyLibraryView: View {
    var body: some View {
        ContentUnavailableView("No Songs", systemImage: "music.note.list",
                               description: Text("Choose Library ▸ Add Music to import FLAC, MP3, AAC or WAV files. Pick .lrc files with the same names to add synced lyrics."))
    }
}
