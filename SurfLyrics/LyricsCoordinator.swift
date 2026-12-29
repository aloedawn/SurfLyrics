import Foundation

/// Owns the pending lookup and its lifetime across playback samples. A stable
/// track ID can keep a successful result across a change of localized metadata.
@MainActor
final class LyricsCoordinator {
    private enum State {
        case idle
        case loading(LyricsQueryIdentity)
        case found(Lyrics, source: String)
        case missing(LyricsQueryIdentity)
        case retry(LyricsQueryIdentity, deadline: TimeInterval)
    }

    private let manager: any MusicManaging
    private let monotonicTime: () -> TimeInterval
    private var trackID: TrackIdentity?
    private var state: State = .idle
    private var task: Task<Void, Never>?

    init(manager: any MusicManaging, monotonicTime: @escaping () -> TimeInterval) {
        self.manager = manager
        self.monotonicTime = monotonicTime
    }

    var current: Lyrics? {
        guard case let .found(lyrics, _) = state else { return nil }
        return lyrics
    }

    var source: String? {
        guard case let .found(_, source) = state else { return nil }
        return source
    }

    var isLoading: Bool { task != nil }

    var hasLyrics: Bool {
        if case .found = state { return true }
        return false
    }

    var retryDelay: TimeInterval? {
        guard case let .retry(_, deadline) = state else { return nil }
        return max(0, deadline - monotonicTime())
    }

    func reset() {
        task?.cancel()
        task = nil
        trackID = nil
        state = .idle
    }

    func update(
        for track: MusicTrack,
        reload: Bool = false,
        onCompletion: @escaping @MainActor () -> Void
    ) {
        let id = track.identity
        if reload || trackID != id {
            reset()
            trackID = id
        }
        if reload { manager.invalidateLyricsCache(for: track) }
        guard track.itemKind.supportsLyricsLookup else {
            reset()
            return
        }
        if hasLyrics { return }

        let query = track.lyricsQueryIdentity
        switch state {
        case .loading(query), .missing(query): return
        case let .retry(previous, deadline) where previous == query && monotonicTime() < deadline:
            return
        default: break
        }

        task?.cancel()
        state = .loading(query)
        task = Task { [weak self, manager] in
            guard !Task.isCancelled else { return }
            let result = await manager.getLyrics(for: track)
            guard !Task.isCancelled, let self, trackID == id, case .loading(query) = state else { return }
            task = nil
            switch result {
            case let .found(lyrics, source): state = .found(lyrics, source: source)
            case .notFound: state = .missing(query)
            case .transientFailure:
                // Reuse the playback sync timer. Provider cooldowns still take
                // priority over a retry, including LRCLIB's Retry-After.
                state = .retry(query, deadline: monotonicTime() + 30)
            }
            onCompletion()
        }
    }
}
