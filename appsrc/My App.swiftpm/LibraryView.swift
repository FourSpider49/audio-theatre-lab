import SwiftUI

/// The song list: tap to play, long-press to remove, "Add" imports several files at once.
struct LibraryView: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var library: MusicLibrary
    @Binding var showImporter: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Library").font(.headline)
                    Text(library.tracks.isEmpty ? "No songs yet" : "\(library.tracks.count) song\(library.tracks.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { showImporter = true } label: {
                    Label("Add", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassCapsule()
                }
                .buttonStyle(.plain)
            }

            if library.tracks.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(library.tracks) { track in row(track) }
                    }
                }
            }

            if library.isImporting { ProgressView("Adding songs…").font(.footnote) }
            if let message = library.message { Text(message).font(.footnote).foregroundStyle(.orange) }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassCard()
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note.list").font(.system(size: 34)).foregroundStyle(.secondary)
            Text("Add FLAC, MP3, AAC or WAV files").font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 140)
    }

    private func row(_ track: Track) -> some View {
        let isCurrent = model.currentTrack?.id == track.id
        return Button { model.open(track) } label: {
            HStack(spacing: 12) {
                Image(systemName: isCurrent ? (model.isPlaying ? "waveform" : "pause.fill") : "music.note")
                    .font(.subheadline)
                    .frame(width: 24)
                    .foregroundStyle(isCurrent ? Color.white : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                        .lineLimit(1)
                    if !track.artist.isEmpty {
                        Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Text(track.durationText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(isCurrent ? 0.14 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) { model.remove(track) } label: { Label("Remove", systemImage: "trash") }
        }
    }
}
