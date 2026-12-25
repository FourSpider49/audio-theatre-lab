import Foundation

struct LyricLine: Identifiable, Hashable {
    let id: Int
    let time: Double?        // seconds; nil for plain (unsynced) lyrics
    let text: String
}

struct LyricsContent: Equatable {
    var lines: [LyricLine]
    var isSynced: Bool

    /// Index of the line being sung at `time` (the last line that has started), or nil before the first line.
    func index(at time: Double) -> Int? {
        guard isSynced, !lines.isEmpty else { return nil }
        var low = 0, high = lines.count - 1, result: Int?
        while low <= high {
            let mid = (low + high) / 2
            if (lines[mid].time ?? 0) <= time { result = mid; low = mid + 1 } else { high = mid - 1 }
        }
        return result
    }
}

/// Reads .lrc files ("[01:23.45] line", several timestamps per line allowed, [offset:+500] honoured, [ar:], [ti:] ignored)
/// and plain text lyrics.
enum LyricsParser {
    static func parse(_ raw: String) -> LyricsContent {
        var timed: [(time: Double, text: String)] = []
        var plain: [String] = []
        var offset = 0.0

        for rawLine in raw.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { plain.append(""); continue }

            var times: [Double] = []
            var sawTag = false
            while line.hasPrefix("["), let close = line.firstIndex(of: "]") {
                sawTag = true
                let tag = String(line[line.index(after: line.startIndex)..<close])
                line = String(line[line.index(after: close)...])
                if let t = timestamp(tag) {
                    times.append(t)
                } else if tag.lowercased().hasPrefix("offset:"),
                          let ms = Double(String(tag.dropFirst(7)).trimmingCharacters(in: .whitespaces)) {
                    offset = ms / 1000
                }
            }
            let text = line.trimmingCharacters(in: .whitespaces)
            if times.isEmpty {
                if !sawTag { plain.append(text) }               // metadata-only lines such as [ar:Artist] are dropped
            } else {
                for t in times { timed.append((t, text)) }
            }
        }

        if !timed.isEmpty {
            let sorted = timed.sorted { $0.time < $1.time }
            let lines = sorted.enumerated().map { LyricLine(id: $0.offset, time: max(0, $0.element.time - offset), text: $0.element.text) }
            return LyricsContent(lines: lines, isSynced: true)
        }
        while plain.last == "" { plain.removeLast() }
        let lines = plain.enumerated().map { LyricLine(id: $0.offset, time: nil, text: $0.element) }
        return LyricsContent(lines: lines, isSynced: false)
    }

    /// "mm:ss.xx" or "mm:ss"; anything else (ar, ti, al, by ...) is not a timestamp.
    private static func timestamp(_ tag: String) -> Double? {
        let parts = tag.split(separator: ":")
        guard parts.count == 2, let minutes = Double(parts[0]), let seconds = Double(parts[1]) else { return nil }
        return minutes * 60 + seconds
    }
}
