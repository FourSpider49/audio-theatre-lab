import Foundation
import AVFoundation
import UIKit

/// One song in the library.
struct Track: Identifiable, Hashable, Codable {
    let id: UUID
    var title: String
    var artist: String
    var album: String
    var fileName: String             // audio file inside the library folder
    var duration: Double             // seconds
    var artworkFileName: String?     // cover image (JPEG) inside the library folder
    var lyricsFileName: String?      // .lrc (synced) or .txt (plain) inside the library folder
    var lyricsLookupDone = false     // synced lyrics were already searched online (found or not)
    var lyricsOffset = 0.0           // seconds the lyrics are shifted later (+) or earlier (-)

    init(id: UUID, title: String, artist: String, album: String = "", fileName: String, duration: Double,
         artworkFileName: String? = nil, lyricsFileName: String? = nil,
         lyricsLookupDone: Bool = false, lyricsOffset: Double = 0) {
        self.id = id; self.title = title; self.artist = artist; self.album = album
        self.fileName = fileName; self.duration = duration
        self.artworkFileName = artworkFileName; self.lyricsFileName = lyricsFileName
        self.lyricsLookupDone = lyricsLookupDone; self.lyricsOffset = lyricsOffset
    }

    enum CodingKeys: String, CodingKey {
        case id, title, artist, album, fileName, duration, artworkFileName, lyricsFileName, lyricsLookupDone, lyricsOffset
    }

    /// Tolerant: libraries saved by earlier versions (without album / artwork / lyrics) still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        artist = (try? c.decode(String.self, forKey: .artist)) ?? ""
        album = (try? c.decode(String.self, forKey: .album)) ?? ""
        fileName = try c.decode(String.self, forKey: .fileName)
        duration = (try? c.decode(Double.self, forKey: .duration)) ?? 0
        artworkFileName = try? c.decode(String.self, forKey: .artworkFileName)
        lyricsFileName = try? c.decode(String.self, forKey: .lyricsFileName)
        lyricsLookupDone = (try? c.decode(Bool.self, forKey: .lyricsLookupDone)) ?? false
        lyricsOffset = (try? c.decode(Double.self, forKey: .lyricsOffset)) ?? 0
    }

    var durationText: String {
        let total = Int(duration.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
    var albumTitle: String { album.isEmpty ? "Singles" : album }
    var artistName: String { artist.isEmpty ? "Unknown Artist" : artist }
}

/// An album or an artist: a titled list of songs.
struct TrackGroup: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let tracks: [Track]
    let artworkTrack: Track?
}

/// The user's songs. Picked files are COPIED into the app's own folder (so they keep working after a relaunch),
/// together with their cover art and lyrics, and the list is saved as JSON next to them.
@MainActor
final class MusicLibrary: ObservableObject {
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var isImporting = false
    @Published var message: String?

    private let folder: URL
    private let indexURL: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        folder = base.appendingPathComponent("EightDLibrary", isDirectory: true)
        indexURL = folder.appendingPathComponent("library.json")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        load()
    }

    func url(for track: Track) -> URL { folder.appendingPathComponent(track.fileName) }
    func artworkURL(for track: Track?) -> URL? { track?.artworkFileName.map { folder.appendingPathComponent($0) } }
    func lyricsURL(for track: Track?) -> URL? { track?.lyricsFileName.map { folder.appendingPathComponent($0) } }

    // MARK: Groups

    func albums() -> [TrackGroup] { groups { "\($0.albumTitle)|\($0.artistName)" } title: { $0.albumTitle } subtitle: { $0.artistName } }
    func artists() -> [TrackGroup] { groups { $0.artistName } title: { $0.artistName } subtitle: { _ in "" } }

    private func groups(key: (Track) -> String, title: (Track) -> String, subtitle: (Track) -> String) -> [TrackGroup] {
        Dictionary(grouping: tracks, by: key)
            .map { id, list in
                TrackGroup(id: id, title: title(list[0]), subtitle: subtitle(list[0]), tracks: list,
                           artworkTrack: list.first(where: { $0.artworkFileName != nil }) ?? list.first)
            }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    // MARK: Import

    /// Copies the picked files into the library. Pick .lrc / .txt files with the same name as a song to attach
    /// its lyrics. Returns the songs that were added (in the order picked).
    private static let audioExtensions: Set<String> = ["mp3", "m4a", "wav"]
    private static let scanIndexKey = "EightDLocationScanIndex"

    private static func audioFiles(in root: URL, excluding managed: URL? = nil) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let entries = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var found: [URL] = []
        for case let url as URL in entries {
            if url.standardizedFileURL.path == managed?.standardizedFileURL.path {
                entries.skipDescendants()
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isSymbolicLink == true { entries.skipDescendants(); continue }
            if values.isRegularFile == true, audioExtensions.contains(url.pathExtension.lowercased()) {
                found.append(url)
            }
        }
        return found
    }

    func scanLocalFolders() async {
        guard !isImporting else { return }
        let fm = FileManager.default
        let roots: [(FileManager.SearchPathDirectory, String)] = [
            (.documentDirectory, "documents"), (.applicationSupportDirectory, "support")
        ]
        var seen = Set(UserDefaults.standard.stringArray(forKey: Self.scanIndexKey) ?? [])
        isImporting = true
        defer { isImporting = false }
        var changed = false
        for (kind, label) in roots {
            guard let root = fm.urls(for: kind, in: .userDomainMask).first else { continue }
            let prefix = root.standardizedFileURL.path + "/"
            for url in Self.audioFiles(in: root, excluding: folder) {
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(prefix) else { continue }
                let key = label + ":" + path.dropFirst(prefix.count)
                guard !seen.contains(key) else { continue }
                if let track = await Self.copyAndDescribe(url, lyrics: nil, into: folder) {
                    tracks.append(track)
                    seen.insert(key)
                    changed = true
                }
            }
        }
        if changed {
            save()
            UserDefaults.standard.set(Array(seen), forKey: Self.scanIndexKey)
        }
    }

    func importFiles(_ urls: [URL]) async -> [Track] {
        guard !isImporting else {
            message = "The library is busy. Try adding files again shortly."
            return []
        }
        var scoped: [URL] = []
        defer { for url in scoped { url.stopAccessingSecurityScopedResource() } }
        var expanded: [URL] = []
        var emptyFolders = 0
        for url in urls {
            if url.startAccessingSecurityScopedResource() { scoped.append(url) }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                let files = Self.audioFiles(in: url)
                if files.isEmpty { emptyFolders += 1 }
                expanded.append(contentsOf: files)
            } else { expanded.append(url) }
        }
        isImporting = true
        defer { isImporting = false }

        let lyricExtensions: Set<String> = ["lrc", "txt"]
        var lyricsByName: [String: URL] = [:]
        for url in expanded where lyricExtensions.contains(url.pathExtension.lowercased()) {
            lyricsByName[url.deletingPathExtension().lastPathComponent.lowercased()] = url
        }
        var unique = Set<URL>()
        let audioFiles = expanded.filter { !lyricExtensions.contains($0.pathExtension.lowercased()) && unique.insert($0.standardizedFileURL).inserted }

        let folder = self.folder
        var added: [Track] = []
        var failed = 0
        for url in audioFiles {
            let lyricsURL = lyricsByName[url.deletingPathExtension().lastPathComponent.lowercased()]
            let track = await Task.detached(priority: .userInitiated) {
                await MusicLibrary.copyAndDescribe(url, lyrics: lyricsURL, into: folder)
            }.value
            if let track { added.append(track) } else { failed += 1 }
        }

        tracks.append(contentsOf: added)
        save()
        message = failed == 0 ? (emptyFolders == 0 ? nil : "No supported audio found in one or more folders.") : "\(failed) file\(failed == 1 ? "" : "s") could not be added"
        DiagnosticsLogger.shared.event("LIB", "imported \(added.count) song(s), \(failed) failed, library now \(tracks.count)")
        return added
    }

    func setLyrics(from source: URL, for track: Track) async {
        let folder = self.folder
        let name = await Task.detached(priority: .userInitiated) {
            MusicLibrary.copyLyrics(source, base: track.id.uuidString, into: folder)
        }.value
        guard let name, let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[index].lyricsFileName = name
        save()
    }

    func setArtwork(from source: URL, for track: Track) async {
        let folder = self.folder
        let name = await Task.detached(priority: .userInitiated) { () -> String? in
            let accessing = source.startAccessingSecurityScopedResource()
            defer { if accessing { source.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: source), let image = UIImage(data: data) else { return nil }
            return MusicLibrary.writeArtwork(image, base: track.id.uuidString, into: folder)
        }.value
        guard let name, let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[index].artworkFileName = name
        save()
    }

    /// Stores lyrics fetched online (synced ones as .lrc, plain ones as .txt) and remembers the lookup was done.
    func saveLyrics(_ text: String, synced: Bool, for track: Track) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        let name = "\(track.id.uuidString)-lyrics.\(synced ? "lrc" : "txt")"
        guard (try? text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)) != nil else { return }
        if let old = tracks[index].lyricsFileName, old != name {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(old))
        }
        tracks[index].lyricsFileName = name
        tracks[index].lyricsLookupDone = true
        save()
    }

    func markLyricsLookupDone(_ track: Track) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[index].lyricsLookupDone = true
        save()
    }

    func setLyricsOffset(_ seconds: Double, for track: Track) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[index].lyricsOffset = max(-10, min(10, seconds))
        save()
    }

    func remove(_ track: Track) {
        for name in [track.fileName, track.artworkFileName, track.lyricsFileName].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        tracks.removeAll { $0.id == track.id }
        save()
    }

    // MARK: Import work (background)

    nonisolated private static func copyAndDescribe(_ source: URL, lyrics lyricsSource: URL?, into folder: URL) async -> Track? {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }

        let id = UUID()
        let base = id.uuidString
        let ext = source.pathExtension.isEmpty ? "audio" : source.pathExtension.lowercased()
        let fileName = "\(base).\(ext)"
        let destination = folder.appendingPathComponent(fileName)
        do {
            var coordinationError: NSError?
            var copyError: Error?
            NSFileCoordinator(filePresenter: nil).coordinate(
                readingItemAt: source, options: [], error: &coordinationError
            ) { readableURL in
                do { try FileManager.default.copyItem(at: readableURL, to: destination) }
                catch { copyError = error }
            }
            if let coordinationError { throw coordinationError }
            if let copyError { throw copyError }
            let file = try AVAudioFile(forReading: destination)          // proves it can be played, gives the length
            let duration = Double(file.length) / file.processingFormat.sampleRate

            var title = source.deletingPathExtension().lastPathComponent
            var artist = ""
            var album = ""
            var artworkData: Data?
            var embeddedLyrics: String?

            let asset = AVURLAsset(url: destination)
            if let items = try? await asset.load(.metadata) {
                for item in items {
                    if let key = item.commonKey {
                        if key == .commonKeyTitle, let v = try? await item.load(.stringValue), !v.isEmpty { title = v }
                        if key == .commonKeyArtist, let v = try? await item.load(.stringValue), !v.isEmpty { artist = v }
                        if key == .commonKeyAlbumName, let v = try? await item.load(.stringValue), !v.isEmpty { album = v }
                        if key == .commonKeyArtwork, artworkData == nil { artworkData = try? await item.load(.dataValue) }
                    }
                    if let identifier = item.identifier,
                       identifier == .id3MetadataUnsynchronizedLyric || identifier == .iTunesMetadataLyrics,
                       let text = try? await item.load(.stringValue), !text.isEmpty {
                        embeddedLyrics = text
                    }
                }
            }

            var artworkName: String?
            if let data = artworkData, let image = UIImage(data: data) {
                artworkName = writeArtwork(image, base: base, into: folder)
            }

            var lyricsName: String?
            if let lyricsSource {
                lyricsName = copyLyrics(lyricsSource, base: base, into: folder)
            } else if let embeddedLyrics {
                let name = "\(base)-lyrics.txt"
                if (try? embeddedLyrics.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)) != nil {
                    lyricsName = name
                }
            }

            return Track(id: id, title: title, artist: artist, album: album, fileName: fileName, duration: duration,
                         artworkFileName: artworkName, lyricsFileName: lyricsName)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
    }

    nonisolated private static func copyLyrics(_ source: URL, base: String, into folder: URL) -> String? {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let ext = source.pathExtension.lowercased() == "lrc" ? "lrc" : "txt"
        let name = "\(base)-lyrics.\(ext)"
        let destination = folder.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        return (try? FileManager.default.copyItem(at: source, to: destination)) != nil ? name : nil
    }

    /// Saves a cover image as a JPEG of at most 1200 px.
    nonisolated private static func writeArtwork(_ image: UIImage, base: String, into folder: URL) -> String? {
        let longest = max(image.size.width, image.size.height)
        let scale = longest > 1200 ? 1200 / longest : 1
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = rendered.jpegData(compressionQuality: 0.85), !jpeg.isEmpty else { return nil }
        let name = "\(base)-art.jpg"
        return (try? jpeg.write(to: folder.appendingPathComponent(name), options: .atomic)) != nil ? name : nil
    }

    // MARK: Persistence

    private func save() {
        if let data = try? JSONEncoder().encode(tracks) { try? data.write(to: indexURL, options: .atomic) }
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let list = try? JSONDecoder().decode([Track].self, from: data) else { return }
        tracks = list.filter { FileManager.default.fileExists(atPath: url(for: $0).path) }
    }
}
