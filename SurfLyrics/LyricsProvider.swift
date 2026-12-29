import Foundation

enum LyricsProvider: Int, CaseIterable, Hashable, Sendable {
    // Stable identifiers shared by SurfCore's provider mask and cache.
    case spotifyClient = 0
    case lrclib = 1
    case musixmatch = 2

    var mask: UInt8 { 1 << rawValue }

    var displayName: String {
        switch self {
        case .spotifyClient: "Spotify 클라이언트"
        case .lrclib: "LRCLIB"
        case .musixmatch: "Musixmatch"
        }
    }
}

/// Final result after trying all enabled providers, including alternative metadata.
enum LyricsResolution: Equatable, Sendable {
    case found(Lyrics, source: String)
    case notFound
    case transientFailure

    var lyrics: Lyrics? {
        guard case let .found(lyrics, _) = self else { return nil }
        return lyrics
    }

    var source: String? {
        guard case let .found(_, source) = self else { return nil }
        return source
    }
}

enum LyricsFetchResult: Equatable, Sendable {
    case found(Lyrics)
    case notFound
    case transientFailure

    var lyrics: Lyrics? {
        guard case let .found(lyrics) = self else { return nil }
        return lyrics
    }
}
