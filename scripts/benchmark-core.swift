// Built against both source revisions by benchmark-core.py. No players or network.
import Darwin
import Foundation

@main
private enum CoreBenchmark {
    static let titles = ["테스트 곡", "Fixture Song", "サンプル 曲", "Café Test"]
    static let lineCount = 96
    static let candidateCount = 16
    static let trackCount = 128 // Two full cache capacities. Each first access must miss.

    static func trackID(_ index: Int) -> String { String(format: "%022d", index % trackCount) }

    static func text(_ title: String, _ index: Int) -> String {
        index % 12 == 7 ? "" : "\(title) #\(index)"
    }

    static func fixture(_ title: String) -> String {
        (0..<lineCount).map { index in
            let seconds = index * 2
            return String(format: "[%02d:%02d.25]", seconds / 60, seconds % 60) + text(title, index)
        }.joined(separator: "\r\n")
    }

    // Generate response bytes before starting the timer. A wrong winner would
    // return different lines and fail the same validation as a malformed parse.
    static func payload(slot: Int, scenario: String) throws -> Data {
        let title = titles[slot % titles.count]
        if scenario == "spotify" {
            let lines = (0..<lineCount).map { index in
                ["startTimeMs": String(index * 2_000 + 250), "words": text(title, index)]
            }
            return try JSONSerialization.data(withJSONObject: [
                "status": "found", "trackID": trackID(slot), "syncType": "LINE_SYNCED", "lines": lines,
            ], options: .sortedKeys)
        }
        let correct = fixture(title)
        let other = fixture("Other title")
        if scenario == "exact" { return try JSONSerialization.data(withJSONObject: ["syncedLyrics": correct]) }
        let records: [[String: Any]] = (0..<candidateCount).map { index in
            let isMatch = index == slot
            return [
                "trackName": isMatch ? title : title + (index.isMultiple(of: 3) ? " (Live)" : " \(index)"),
                "artistName": isMatch ? "Fixture Artist" : "Unrelated \(index)",
                "albumName": "Test Album",
                "duration": 192 + Double(index) / 10,
                "syncedLyrics": isMatch ? correct : other,
            ]
        }
        return try JSONSerialization.data(withJSONObject: records, options: .sortedKeys)
    }

    static func sample() -> (cpu: Double, rss: Int) {
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        let seconds = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        let micros = Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
        return (seconds + micros / 1e6, usage.ru_maxrss) // Darwin reports bytes.
    }

    @MainActor
    static func main() async throws {
        let count = Int(CommandLine.arguments[1])!
        let scenario = CommandLine.arguments[2]
        let fixtures = scenario == "spotify" ? trackCount : candidateCount
        let inputs = try (0..<fixtures).map { try payload(slot: $0, scenario: scenario) }
        let decoder = LyricsPayloadDecoder()
        let cache = LyricsCache(capacity: 64)
        var checksum = 0
        var decodes = 0
        let startCPU = sample().cpu
        let start = DispatchTime.now().uptimeNanoseconds
        for index in 0..<count {
            let slot = index % titles.count
            let track = MusicTrack(
                source: .spotify, sourceTrackID: trackID(index),
                name: titles[slot], artist: "Fixture Artist", album: "Test Album",
                durationMs: 192_000, progressMs: 0, isPlaying: true
            )
            let key = LyricsCacheKey(provider: scenario == "spotify" ? .spotifyClient : .lrclib, track: track)
            let data = inputs[index % inputs.count]
            let fetched = await cache.value(for: key) {
                decodes += 1
                if scenario == "spotify" { return SpotifyClientLyricsClient.decode(data, expectedTrack: track) }
                if scenario == "search" { return await decoder.decodeLRCLIBSearch(data, expectedTrack: track) }
                return await decoder.decodeLRCLIB(data)
            }
            let cached = await cache.value(for: key) { fatalError("Expected a cache hit") }
            guard case let .found(lyrics) = cached, cached == fetched, lyrics.lines.count == lineCount
            else { fatalError("Cache or line count mismatch") }
            for line in 0..<lineCount {
                let anchor = 2_000 * line + 250
                let before = lyrics.lookup(at: anchor - 1)
                let current = lyrics.lookup(at: anchor)
                precondition(before.nextLineTimeMs == anchor && current.currentText == text(titles[slot], line))
                checksum &+= anchor + (current.currentText?.utf8.count ?? 0)
            }
        }
        precondition(decodes == count, "Cache eviction mismatch")
        let wall = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        let end = sample()
        print("\(checksum) \(end.cpu - startCPU) \(wall) \(end.rss)")
    }
}
