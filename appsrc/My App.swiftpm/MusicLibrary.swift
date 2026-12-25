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
    @Published private(set) var scanStatus = "D2 · scanned 0 folders · 0 tracks · FIXED-2"
    @Published private(set) var scanWarning = false
    @Published var pickToast: String?

    func noteScanError(_ step: String, _ detail: String) {
        scanWarning = true
        scanStatus = "D2 · ERR \(step): \(detail)"
        print("[FIXED-2] \(scanStatus)")
    }

    private func noteScan(_ step: String, folders: Int, tracks: Int, last: String) {
        scanWarning = tracks == 0
        scanStatus = "D2 · scanned \(folders) folders · \(tracks) tracks" + (tracks == 0 ? " · \(last)" : "")
        print("[FIXED-2] \(step): \(scanStatus), last=\(last)")
    }

    @Published private(set) var folderStatus = "P:–"
    @Published private(set) var folderWarning = false

    private func folderReport(_ text: String, warning: Bool) {
        folderStatus = text
        folderWarning = warning
        print("[FIXED-3] \(text)")
    }

    private static func listFolderAudio(_ root: URL) throws -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey]
        var pending = [root]
        var tracks: [URL] = []
        var firstError: Error?
        while let folder = pending.popLast() {
            do {
                let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                          options: [.skipsHiddenFiles])
                for url in entries {
                    do {
                        let v = try url.resourceValues(forKeys: Set(keys))
                        if v.isSymbolicLink == true || v.isPackage == true { continue }
                        if v.isDirectory == true { pending.append(url) }
                        else if v.isRegularFile == true, audioExtensions.contains(url.pathExtension.lowercased()) {
                            tracks.append(url)
                        }
                    } catch { if firstError == nil { firstError = error } }
                }
            } catch { if firstError == nil { firstError = error } }
        }
        if tracks.isEmpty, let firstError { throw firstError }
        return tracks
    }

    func importPickedFolders(_ urls: [URL]) async {
        guard !urls.isEmpty else { folderReport("P:ERR no folder URL returned", warning: true); return }
        for url in urls { await importPickedFolder(url) }
    }

    private func importPickedFolder(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        folderReport("P:\(scoped ? "ok" : "en"):scanning \(name)", warning: false)
        var files: [URL]
        var fallback = !scoped
        do {
            if scoped {
                do {
                    var folders = 0, issues = 0
                    files = try Self.audioFiles(in: url, folders: &folders, issues: &issues)
                    if files.isEmpty || issues > 0 {
                        fallback = true
                        files = try Self.listFolderAudio(url)
                    }
                } catch {
                    fallback = true
                    files = try Self.listFolderAudio(url)
                }
            } else {
                files = try Self.listFolderAudio(url)
            }
        } catch {
            pickToast = "Picked: \(name) · found 0"
            folderReport("P:ERR \(name): \(error.localizedDescription)", warning: true)
            return
        }
        pickToast = "Picked: \(name) · found \(files.count)"
        guard !files.isEmpty else {
            folderReport(fallback ? "P:ERR fallback found 0 · \(name)" : "P:0:found 0 · \(name)", warning: true)
            return
        }
        for _ in 0..<50 {
            if !isImporting { break }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { folderReport("P:ERR \(name): import cancelled", warning: true); return }
        }
        guard !isImporting else { folderReport("P:ERR \(name): library busy", warning: true); return }
        let added = await importFiles(files)
        let route = fallback ? "en" : "ok"
        folderReport(added.count == files.count ? "P:\(route):found \(files.count)" :
            "P:ERR copy/decode · found \(files.count), added \(added.count)", warning: added.count != files.count)
    }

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
    private static let audioExtensions: Set<String> = ["mp3", "m4a", "wav", "aac", "flac"]
    private static let scanIndexKey = "EightDLocationScanIndex"

    private static func audioFiles(in root: URL, excluding managed: URL? = nil, folders: inout Int, issues: inout Int) throws -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey]
        var enumerationError: Error?
        guard let entries = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in enumerationError = error; return true }
        ) else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: root.path]) }
        folders += 1
        var found: [URL] = []
        for case let url as URL in entries {
            if url.standardizedFileURL.path == managed?.standardizedFileURL.path {
                entries.skipDescendants()
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { issues += 1; continue }
            if values.isSymbolicLink == true { entries.skipDescendants(); continue }
            if values.isDirectory == true { folders += 1 }
            if values.isRegularFile == true, audioExtensions.contains(url.pathExtension.lowercased()) {
                found.append(url)
            }
        }
        if let enumerationError { throw enumerationError }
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
        var folders = 0, issues = 0, found = 0
        var paths: [String] = []
        var scanError: String?
        for (kind, label) in roots {
            guard let root = fm.urls(for: kind, in: .userDomainMask).first else { continue }
            let prefix = root.standardizedFileURL.path + "/"
            paths.append(root.path)
            let files: [URL]
            do { files = try Self.audioFiles(in: root, excluding: folder, folders: &folders, issues: &issues) }
            catch { issues += 1; scanError = "\(root.path): \(error.localizedDescription)"; continue }
            found += files.count
            for url in files {
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(prefix) else { continue }
                let key = label + ":" + path.dropFirst(prefix.count)
                guard !seen.contains(key) else { continue }
                if let track = await Self.copyAndDescribe(url, lyrics: nil, into: folder) {
                    tracks.append(track)
                    seen.insert(key)
                    changed = true
                } else { issues += 1 }
            }
        }
        noteScan("local scan", folders: folders, tracks: found, last: paths.last ?? "–")
        if let scanError { noteScanError("local scan", scanError) }
        else if issues > 0 { noteScanError("local copy/decode", "\(issues) failed; \(paths.last ?? "–")") }
        if found == 0 || issues > 0 {
            message = "Step: local library scan/copy/decode. Paths scanned: \(paths.joined(separator: ", ")). Issues: \(issues). Scanned \(folders) folders, \(found) tracks. (FIXED-2)"
        }
        if changed {
            save()
            UserDefaults.standard.set(Array(seen), forKey: Self.scanIndexKey)
        }
    }

    func importFiles(_ urls: [URL]) async -> [Track] {
        guard !isImporting else {
            message = "Step: import queue (busy). Paths scanned: none. Files found: 0. Try again shortly. (FIXED-2)"
            return []
        }
        var scoped: [URL] = []
        defer { for url in scoped { url.stopAccessingSecurityScopedResource() } }
        var expanded: [URL] = []
        message = nil
        var folders = 0, scanIssues = 0, emptyFolders = 0
        var scanError: String?
        for url in urls {
            if url.startAccessingSecurityScopedResource() { scoped.append(url) }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                do {
                    let files = try Self.audioFiles(in: url, folders: &folders, issues: &scanIssues)
                    if files.isEmpty { emptyFolders += 1 }
                    pickToast = "Picked: \(url.lastPathComponent) · found \(files.count)"
                    expanded.append(contentsOf: files)
                } catch {
                    scanIssues += 1
                    scanError = "\(url.path): \(error.localizedDescription)"
                    pickToast = "Picked: \(url.lastPathComponent) · found 0"
                }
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
        noteScan("picked files", folders: folders, tracks: audioFiles.count, last: urls.last?.path ?? "–")
        if let scanError { noteScanError("folder scan", scanError) }
        else if failed > 0 { noteScanError("audio copy/decode", "\(failed) failed; \(urls.last?.path ?? "–")") }
        if failed > 0 || emptyFolders > 0 || scanIssues > 0 || audioFiles.isEmpty {
            let step = failed > 0 ? "audio copy/decode" : "picked folder scan"
            message = "Step: \(step). Paths scanned: \(urls.map(\.path).joined(separator: ", ")). Failed: \(failed + scanIssues). Scanned \(folders) folders, \(audioFiles.count) tracks. (FIXED-2)"
        }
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
