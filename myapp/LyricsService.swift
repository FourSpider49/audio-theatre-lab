import Foundation

/// Synced lyrics from LRCLIB (an open lyrics database, https://lrclib.net).
/// Apple Music's own files only carry PLAIN lyrics (no timestamps), so there is nothing to sync to; LRCLIB has the
/// same lyrics with a timestamp per line, matched here by title, artist, album and exact duration.
enum LyricsService {
    struct Lyrics {
        var synced: String?
        var plain: String?
    }

    private struct Record: Decodable {
        let trackName: String?
        let artistName: String?
        let duration: Double?
        let instrumental: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    /// nil = the service could not be reached at all; otherwise whatever was found (possibly nothing).
    static func lookup(title: String, artist: String, album: String, duration: Double) async -> Lyrics? {
        var reached = false
        var fallbackPlain: String?

        // 1. Exact match (what a player with full tags gets): title + artist + album + duration (+/- 2 s).
        if let (status, data) = await send("/api/get", ["track_name": title, "artist_name": artist,
                                                         "album_name": album, "duration": String(Int(duration.rounded()))]) {
            reached = true
            if status == 200, let record = try? JSONDecoder().decode(Record.self, from: data) {
                if let synced = record.syncedLyrics, !synced.isEmpty { return Lyrics(synced: synced, plain: record.plainLyrics) }
                fallbackPlain = record.plainLyrics
            }
        }

        // 2. Searches, from strict to loose (editions like "(Remastered)" and featured artists removed).
        let cleanedTitle = cleanTitle(title)
        let mainArtist = firstArtist(artist)
        let attempts: [[String: String]] = [
            ["track_name": title, "artist_name": artist],
            ["track_name": cleanedTitle, "artist_name": mainArtist],
            ["q": "\(cleanedTitle) \(mainArtist)"]
        ]
        for query in attempts {
            guard let (status, data) = await send("/api/search", query) else { continue }
            reached = true
            guard status == 200, let list = try? JSONDecoder().decode([Record].self, from: data) else { continue }
            if let pick = bestSynced(in: list, title: cleanedTitle, duration: duration) {
                return Lyrics(synced: pick.syncedLyrics, plain: pick.plainLyrics)
            }
            if fallbackPlain == nil {
                fallbackPlain = list.first(where: { !($0.plainLyrics ?? "").isEmpty })?.plainLyrics
            }
        }
        return reached ? Lyrics(synced: nil, plain: fallbackPlain) : nil
    }

    // MARK: Matching

    /// The synced record for the same recording: same title, duration within a few seconds (a different version of a
    /// song would drift out of sync), closest duration first.
    private static func bestSynced(in list: [Record], title: String, duration: Double) -> Record? {
        let wanted = normalize(title)
        let candidates = list.filter { !($0.syncedLyrics ?? "").isEmpty && $0.instrumental != true }
        let sameTitle = candidates.filter {
            let found = normalize(cleanTitle($0.trackName ?? ""))
            return found == wanted || found.contains(wanted) || wanted.contains(found)
        }
        return sameTitle
            .filter { abs(($0.duration ?? duration) - duration) <= 5 }
            .min { abs(($0.duration ?? duration) - duration) < abs(($1.duration ?? duration) - duration) }
    }

    private static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func cleanTitle(_ text: String) -> String {
        var t = text.replacingOccurrences(of: "\\s*[\\(\\[][^\\)\\]]*[\\)\\]]", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\s+-\\s+.*$", with: "", options: .regularExpression)
        let trimmed = t.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? text : trimmed
    }

    private static func firstArtist(_ text: String) -> String {
        let first = text.components(separatedBy: CharacterSet(charactersIn: ",&;")).first ?? text
        return first.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Network

    private static func send(_ path: String, _ query: [String: String]) async -> (Int, Data)? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "lrclib.net"
        components.path = path
        components.queryItems = query.filter { !$0.value.isEmpty }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("SpatialRemix/1.0 (personal iPad music player)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, data)
    }
}
