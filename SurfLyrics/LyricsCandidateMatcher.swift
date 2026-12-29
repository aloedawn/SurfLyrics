import Foundation

struct LyricsCandidate: Equatable, Sendable, Encodable {
    private enum CodingKeys: String, CodingKey {
        case trackName = "title"
        case artistName = "artist"
        case albumName = "album"
        case durationMs = "duration_ms"
    }

    let trackName: String
    let artistName: String
    let albumName: String?
    let durationMs: Int?

    init(
        trackName: String,
        artistName: String,
        albumName: String? = nil,
        durationMs: Int? = nil
    ) {
        self.trackName = trackName
        self.artistName = artistName
        self.albumName = albumName
        self.durationMs = durationMs
    }
}

struct LyricsCandidateMatcher: Sendable {
    static let `default` = LyricsCandidateMatcher()

    private let likelyMatchThreshold: Double
    private let ambiguityMargin: Double

    init(
        likelyMatchThreshold: Double = 0.74,
        ambiguityMargin: Double = 0.06
    ) {
        self.likelyMatchThreshold = likelyMatchThreshold
        self.ambiguityMargin = ambiguityMargin
    }

    func isLikelyMatch(_ candidate: LyricsCandidate, for track: MusicTrack) -> Bool {
        bestMatchIndex(for: track, among: [candidate]) != nil
    }

    func bestMatchIndex(
        for track: MusicTrack,
        among candidates: [LyricsCandidate]
    ) -> Int? {
        guard !candidates.isEmpty else { return nil }
        let expected = LyricsCandidate(
            trackName: track.name, artistName: track.artist,
            albumName: track.album, durationMs: track.durationMs
        )
        // Send metadata once per search. Lyrics stay in the decoder until the winner is known.
        guard let data = try? JSONEncoder().encode([expected] + candidates) else { return nil }
        let index = data.withUnsafeBytes { buffer in
            sl_best_match(
                buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count,
                likelyMatchThreshold, ambiguityMargin
            )
        }
        return candidates.indices.contains(index) ? index : nil
    }

    func bestMatch(
        for track: MusicTrack,
        among candidates: [LyricsCandidate]
    ) -> LyricsCandidate? {
        guard let index = bestMatchIndex(for: track, among: candidates) else { return nil }
        return candidates[index]
    }
}
