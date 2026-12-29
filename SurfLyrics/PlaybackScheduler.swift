import Foundation

/// Every new playback sample replaces the position anchor, including seeks.
struct PlaybackClock {
    let track: MusicTrack
    let sampledAt: TimeInterval

    func progress(at uptime: TimeInterval) -> Int {
        guard track.isPlaying else { return track.progressMs }
        let elapsed = (max(0, uptime - sampledAt) * 1_000).rounded()
        let elapsedMs = elapsed < Double(Int.max) ? Int(elapsed) : Int.max
        return SurfCore.progress(
            anchorMs: track.progressMs, elapsedMs: elapsedMs, durationMs: track.durationMs
        )
    }
}

/// A callback can already be queued on the main actor when a seek or a
/// metadata event replaces its timer. Only the owner of the current generation
/// can consume the scheduled action.
@MainActor
final class PlaybackTimer {
    private var timer: Timer?
    private var action: (@MainActor () -> Void)?
    private(set) var generation: UInt = 0
    private(set) var interval: TimeInterval?
    var tolerance: TimeInterval? { timer?.tolerance }
    var fireDate: Date? { timer?.fireDate }

    func schedule(
        after delay: TimeInterval,
        tolerance: TimeInterval,
        onlyIfEarlier: Bool = false,
        action: @escaping @MainActor () -> Void
    ) {
        let date = Date().addingTimeInterval(delay)
        if onlyIfEarlier, let timer, timer.isValid, timer.fireDate <= date { return }
        cancel()
        interval = delay
        self.action = action
        let generation = self.generation
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.fire(generation: generation)
            }
        }
        timer.tolerance = tolerance
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func fire(generation: UInt) {
        guard generation == self.generation, let action else { return }
        cancel()
        action()
    }

    func cancel() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
        interval = nil
        action = nil
    }
}

@MainActor
final class PlaybackScheduler {
    let sync = PlaybackTimer()
    let lyric = PlaybackTimer()

    func stop() {
        lyric.cancel()
        sync.cancel()
    }

    func scheduleLyric(
        playing: Bool, progressMs: Int, nextLineTimeMs: Int?,
        action: @escaping @MainActor () -> Void
    ) {
        guard playing, let nextLineTimeMs else {
            lyric.cancel()
            return
        }
        let delay = Double(nextLineTimeMs - progressMs) / 1_000
        lyric.schedule(after: max(0.05, delay), tolerance: 0.03, action: action)
    }

    func scheduleSync(
        track: MusicTrack, progressMs: Int, lyrics: LyricsCoordinator, onlyIfEarlier: Bool,
        action: @escaping @MainActor () -> Void
    ) {
        var delay = Double(SurfCore.syncIntervalMs(
            playing: track.isPlaying, loading: lyrics.isLoading, hasLyrics: lyrics.hasLyrics,
            durationMs: track.durationMs, positionMs: progressMs
        )) / 1_000
        var tolerance: TimeInterval
        if !track.isPlaying {
            tolerance = 5
        } else if lyrics.isLoading {
            tolerance = 1
        } else if !lyrics.hasLyrics {
            tolerance = 2
        } else {
            tolerance = positionOnly(track: track, progressMs: progressMs, lyrics: lyrics) ? 0.4 : 0.2
        }

        if let retryDelay = lyrics.retryDelay {
            delay = min(delay, max(0.05, retryDelay))
            tolerance = min(tolerance, max(0, retryDelay - delay))
        }
        sync.schedule(after: delay, tolerance: tolerance, onlyIfEarlier: onlyIfEarlier, action: action)
    }

    func probeMode(track: MusicTrack, progressMs: Int, lyrics: LyricsCoordinator) -> PlaybackProbeMode {
        positionOnly(track: track, progressMs: progressMs, lyrics: lyrics)
            ? .positionOnly(expectedProgressMs: progressMs) : .trackAndState
    }

    private func positionOnly(track: MusicTrack, progressMs: Int, lyrics: LyricsCoordinator) -> Bool {
        SurfCore.probePositionOnly(
            playing: track.isPlaying, loading: lyrics.isLoading, hasLyrics: lyrics.hasLyrics,
            durationMs: track.durationMs, positionMs: progressMs
        )
    }
}
