import SwiftUI

/// Albums (cover grid) or Artists (list). Either opens a detail page with the songs.
struct AlbumsView: View {
    enum Kind { case albums, artists }

    @ObservedObject var model: PlayerModel
    @ObservedObject var library: MusicLibrary
    let search: String
    let kind: Kind

    private var groups: [TrackGroup] {
        let all = kind == .albums ? library.albums() : library.artists()
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.subtitle.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        Group {
            if kind == .albums { grid } else { list }
        }
        .navigationTitle(kind == .albums ? "Albums" : "Artists")
        .navigationDestination(for: TrackGroup.self) { GroupDetailView(model: model, library: library, group: $0) }
        .overlay { if library.tracks.isEmpty { EmptyLibraryView() } }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 210), spacing: 22)], spacing: 26) {
                ForEach(groups) { group in
                    NavigationLink(value: group) {
                        VStack(alignment: .leading, spacing: 8) {
                            ArtworkView(url: library.artworkURL(for: group.artworkTrack),
                                        seed: group.title, size: 170, cornerRadius: 10)
                                .shadow(color: Color.black.opacity(0.2), radius: 8, y: 4)
                            Text(group.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(group.subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(width: 170, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(24)
        }
    }

    private var list: some View {
        List(groups) { group in
            NavigationLink(value: group) {
                HStack(spacing: 12) {
                    ArtworkView(url: library.artworkURL(for: group.artworkTrack), seed: group.title, size: 44, cornerRadius: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.title).font(.body)
                        Text("\(group.tracks.count) song\(group.tracks.count == 1 ? "" : "s")")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.plain)
    }
}

/// One album or artist: cover, Play / Shuffle and the song list.
struct GroupDetailView: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var library: MusicLibrary
    let group: TrackGroup

    /// The group's songs as they are now (so removed songs disappear and edited ones refresh).
    private var tracks: [Track] {
        library.tracks.filter { t in group.tracks.contains(where: { $0.id == t.id }) }
    }

    var body: some View {
        List {
            header
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 16, trailing: 16))
            ForEach(tracks) { track in
                Button { model.open(track, in: tracks) } label: {
                    SongRow(track: track, library: library,
                            isCurrent: model.currentTrack?.id == track.id, isPlaying: model.isPlaying)
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.plain)
        .navigationTitle(group.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 22) {
            ArtworkView(url: library.artworkURL(for: group.artworkTrack), seed: group.title, size: 180, cornerRadius: 12)
                .shadow(color: Color.black.opacity(0.25), radius: 12, y: 6)
            VStack(alignment: .leading, spacing: 8) {
                Text(group.title).font(.title.bold()).lineLimit(2)
                if !group.subtitle.isEmpty { Text(group.subtitle).font(.title3).foregroundStyle(.secondary) }
                HStack(spacing: 10) {
                    Button {
                        if let first = tracks.first { model.shuffle = false; model.open(first, in: tracks) }
                    } label: { Label("Play", systemImage: "play.fill").frame(minWidth: 70) }
                        .buttonStyle(.borderedProminent)
                    Button {
                        if let pick = tracks.randomElement() { model.shuffle = true; model.open(pick, in: tracks) }
                    } label: { Label("Shuffle", systemImage: "shuffle").frame(minWidth: 70) }
                        .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
    }
}
