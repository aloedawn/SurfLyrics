import Foundation

@MainActor
protocol MusicManaging: AnyObject {
    func getCurrentTrack(preferredPlayer: MusicPlayer?, probeMode: PlaybackProbeMode) async -> MusicPlaybackResult
    func getLyrics(for track: MusicTrack) async -> LyricsResolution
    func invalidateLyricsCache(for track: MusicTrack)
    func invalidateSpotifyEndpoint()
}

extension MusicManaging {
    func getCurrentTrack(preferredPlayer: MusicPlayer?) async -> MusicPlaybackResult {
        await getCurrentTrack(preferredPlayer: preferredPlayer, probeMode: .fullMetadata)
    }

    func invalidateLyricsCache(for track: MusicTrack) {}
    func invalidateSpotifyEndpoint() {}
}

@MainActor
final class MusicManager: MusicManaging {
    private let playbackClient: MusicPlaybackClient
    private let lyricsService: LyricsService

    init(
        preferences: AppPreferences = AppPreferences(),
        playbackClient: MusicPlaybackClient = MusicPlaybackClient(),
        lyricsService: LyricsService? = nil
    ) {
        self.playbackClient = playbackClient
        self.lyricsService = lyricsService ?? LyricsService(preferences: preferences)
    }

    func getCurrentTrack(
        preferredPlayer: MusicPlayer?,
        probeMode: PlaybackProbeMode
    ) async -> MusicPlaybackResult {
        await playbackClient.getCurrentTrack(
            preferredPlayer: preferredPlayer,
            probeMode: probeMode
        )
    }

    func getLyrics(for track: MusicTrack) async -> LyricsResolution {
        await lyricsService.getLyrics(for: track)
    }

    func invalidateLyricsCache(for track: MusicTrack) {
        lyricsService.invalidateCache(for: track)
    }

    func invalidateSpotifyEndpoint() {
        Task { await lyricsService.invalidateSpotifyEndpoint() }
    }
}

/// Coalesce notifications while an Apple Event probe is running. The newest
/// player preference and the most complete pending probe are independent.
@MainActor
final class PlaybackCoordinator {
    private let manager: any MusicManaging
    private var preferredPlayer: MusicPlayer?
    private var nextPlayer: MusicPlayer?
    private var nextMode: PlaybackProbeMode?
    private var task: Task<Void, Never>?

    init(manager: any MusicManaging) {
        self.manager = manager
    }

    var isRefreshing: Bool { task != nil }

    func request(
        preferredPlayer: MusicPlayer?,
        mode: PlaybackProbeMode,
        onResult: @escaping @MainActor (MusicPlaybackResult) -> Void
    ) {
        if let preferredPlayer { nextPlayer = preferredPlayer }
        nextMode = nextMode?.merged(with: mode) ?? mode
        guard !isRefreshing else { return }

        task = Task { [weak self, manager] in
            while !Task.isCancelled, let (player, mode) = self?.dequeue() {
                let result = await manager.getCurrentTrack(preferredPlayer: player, probeMode: mode)
                guard !Task.isCancelled, let self else { return }
                if let track = result.track { self.preferredPlayer = track.source }
                onResult(result)
            }
            if !Task.isCancelled { self?.task = nil }
        }
    }

    private func dequeue() -> (MusicPlayer?, PlaybackProbeMode)? {
        guard let mode = nextMode else { return nil }
        defer {
            nextPlayer = nil
            nextMode = nil
        }
        return (nextPlayer ?? preferredPlayer, mode)
    }

    func cancel() {
        task?.cancel()
        task = nil
        nextPlayer = nil
        nextMode = nil
    }
}
