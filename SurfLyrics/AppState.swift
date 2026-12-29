import AppKit
import Combine
import Foundation

@MainActor
final class AppState: ObservableObject {
    @Published private(set) var statusText = ""
    @Published private(set) var sourceText: String?
    @Published private(set) var needsAutomationPermission = false

    private let musicManager: any MusicManaging
    private let textFormatter: StatusTextFormatter
    private let workspaceNotificationCenter: NotificationCenter
    private let monotonicTime: () -> TimeInterval
    private let onSpotifyTerminated: @MainActor () -> Void

    private let playback: PlaybackCoordinator
    private let lyrics: LyricsCoordinator
    private let scheduler = PlaybackScheduler()
    private var clock: PlaybackClock?
    private var distributedObservers: [NSObjectProtocol] = []
    private var localObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    private var isShuttingDown = false

    var scheduledSyncInterval: TimeInterval? { scheduler.sync.interval }
    var scheduledSyncTolerance: TimeInterval? { scheduler.sync.tolerance }
    var scheduledSyncDate: Date? { scheduler.sync.fireDate }
    var scheduledLyricInterval: TimeInterval? { scheduler.lyric.interval }
    var scheduledLyricTolerance: TimeInterval? { scheduler.lyric.tolerance }
    var scheduledLyricDate: Date? { scheduler.lyric.fireDate }

    init(
        preferences: AppPreferences = AppPreferences(),
        musicManager: (any MusicManaging)? = nil,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        monotonicTime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        onSpotifyTerminated: @escaping @MainActor () -> Void = {
            SpotifyClientConnection.shared.handleSpotifyTerminated()
        }
    ) {
        let manager = musicManager ?? MusicManager(preferences: preferences)
        self.musicManager = manager
        playback = PlaybackCoordinator(manager: manager)
        lyrics = LyricsCoordinator(manager: manager, monotonicTime: monotonicTime)
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.monotonicTime = monotonicTime
        self.onSpotifyTerminated = onSpotifyTerminated
        textFormatter = StatusTextFormatter(preferences: preferences)

        observePlaybackChanges()
        observeSettingsChanges()
        observeWorkspaceChanges()
        requestPlaybackRefresh(probeMode: .fullMetadata)
    }

    private func observePlaybackChanges() {
        for player in MusicPlayer.allCases {
            for notificationName in player.playbackNotificationNames {
                let observer = DistributedNotificationCenter.default().addObserver(
                    forName: notificationName,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.requestPlaybackRefresh(preferredPlayer: player, probeMode: .fullMetadata)
                    }
                }
                distributedObservers.append(observer)
            }
        }
    }

    private func observeSettingsChanges() {
        let displayObserver = NotificationCenter.default.addObserver(
            forName: .settingsDisplayModeChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !isShuttingDown, let clock else { return }
                let progress = clock.progress(at: monotonicTime())
                updateDisplay(for: clock.track, lookup: lyrics.current?.lookup(at: progress))
            }
        }
        localObservers.append(displayObserver)

        let lyricsObserver = NotificationCenter.default.addObserver(
            forName: .settingsLyricsSourcesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !isShuttingDown, let clock else { return }
                updateLyrics(for: clock.track, reload: true)
                renderAndSchedule(progressMs: clock.progress(at: monotonicTime()))
            }
        }
        localObservers.append(lyricsObserver)
    }

    private func observeWorkspaceChanges() {
        let launchObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier
            Task { @MainActor [weak self] in
                guard let self, let bundleID,
                    let player = MusicPlayer.allCases.first(where: { $0.bundleIdentifier == bundleID })
                else { return }
                self.requestPlaybackRefresh(preferredPlayer: player, probeMode: .fullMetadata)
            }
        }
        workspaceObservers.append(launchObserver)

        let terminateObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier
            Task { @MainActor [weak self] in
                guard let self, let bundleID,
                    let player = MusicPlayer.allCases.first(where: { $0.bundleIdentifier == bundleID })
                else { return }
                if player == .spotify {
                    self.onSpotifyTerminated()
                    self.musicManager.invalidateSpotifyEndpoint()
                }
                self.requestPlaybackRefresh(probeMode: .fullMetadata)
            }
        }
        workspaceObservers.append(terminateObserver)

        let wakeObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.requestPlaybackRefresh(probeMode: .fullMetadata)
            }
        }
        workspaceObservers.append(wakeObserver)
    }

    func requestPlaybackRefresh(
        preferredPlayer: MusicPlayer? = nil,
        probeMode: PlaybackProbeMode = .fullMetadata
    ) {
        guard !isShuttingDown else { return }
        if preferredPlayer != nil { scheduler.sync.cancel() }
        playback.request(preferredPlayer: preferredPlayer, mode: probeMode) { [weak self] result in
            self?.applyPlaybackResult(result)
        }
    }

    private func applyPlaybackResult(_ result: MusicPlaybackResult) {
        guard let track = result.track else {
            clock = nil
            lyrics.reset()
            scheduler.stop()
            setSourceText(nil)
            let requiresPermission = result.issue?.requiresAutomationPermission == true
            setNeedsAutomationPermission(requiresPermission)
            setStatusText(requiresPermission ? "⚠ 음악 앱 접근 권한 필요" : "")
            // Workspace and player events restart probing when no player is running.
            guard result.issue != .noRunningPlayers else { return }
            scheduler.sync.schedule(after: 15, tolerance: 5) { [weak self] in
                self?.requestPlaybackRefresh(probeMode: .trackAndState)
            }
            return
        }

        setNeedsAutomationPermission(false)
        clock = PlaybackClock(track: track, sampledAt: monotonicTime())
        updateLyrics(for: track)
        renderAndSchedule(progressMs: track.progressMs)
    }

    private func updateLyrics(for track: MusicTrack, reload: Bool = false) {
        lyrics.update(for: track, reload: reload) { [weak self] in
            guard let self, !isShuttingDown, let clock else { return }
            setSourceText(textFormatter.sourceDescription(for: clock.track, lyricsSource: lyrics.source))
            renderAndSchedule(
                progressMs: clock.progress(at: monotonicTime()),
                keepEarlierSync: !clock.track.isPlaying || lyrics.hasLyrics
            )
        }
        if sourceText == nil || !lyrics.hasLyrics {
            setSourceText(textFormatter.sourceDescription(for: track, lyricsSource: nil))
        }
    }

    private func renderAndSchedule(progressMs: Int, keepEarlierSync: Bool = false) {
        guard let clock else { return }
        renderAndScheduleLine(for: clock.track, progressMs: progressMs)
        scheduler.scheduleSync(
            track: clock.track, progressMs: progressMs, lyrics: lyrics, onlyIfEarlier: keepEarlierSync
        ) { [weak self] in
            guard let self, let clock = self.clock else { return }
            refreshPosition(clock: clock, progressMs: clock.progress(at: monotonicTime()))
        }
    }

    private func renderAndScheduleLine(for track: MusicTrack, progressMs: Int) {
        let lookup = lyrics.current?.lookup(at: progressMs)
        updateDisplay(for: track, lookup: lookup)
        scheduler.scheduleLyric(
            playing: track.isPlaying, progressMs: progressMs, nextLineTimeMs: lookup?.nextLineTimeMs
        ) { [weak self] in
            self?.handleLyricTimer()
        }
    }

    private func handleLyricTimer() {
        guard !isShuttingDown, let clock, clock.track.isPlaying, lyrics.hasLyrics else { return }
        let now = monotonicTime()
        let progressMs = clock.progress(at: now)
        renderAndScheduleLine(for: clock.track, progressMs: progressMs)
        // Piggyback a position check on an existing wakeup.
        guard !playback.isRefreshing, now - clock.sampledAt >= 1.5 else { return }
        scheduler.sync.cancel()
        refreshPosition(clock: clock, progressMs: progressMs)
    }

    private func refreshPosition(clock: PlaybackClock, progressMs: Int) {
        requestPlaybackRefresh(probeMode: scheduler.probeMode(
            track: clock.track, progressMs: progressMs, lyrics: lyrics
        ))
    }

    private func updateDisplay(for track: MusicTrack, lookup: LyricsLookup?) {
        setStatusText(textFormatter.text(
            for: track, lyricsLine: lookup?.currentText, isLoadingLyrics: lyrics.isLoading
        ))
    }

    private func setStatusText(_ text: String) {
        guard statusText != text else { return }
        statusText = text
    }

    private func setSourceText(_ text: String?) {
        guard sourceText != text else { return }
        sourceText = text
    }

    private func setNeedsAutomationPermission(_ needsPermission: Bool) {
        guard needsAutomationPermission != needsPermission else { return }
        needsAutomationPermission = needsPermission
    }

    func shutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        scheduler.stop()
        clock = nil
        playback.cancel()
        lyrics.reset()

        let distributedCenter = DistributedNotificationCenter.default()
        distributedObservers.forEach(distributedCenter.removeObserver)
        localObservers.forEach(NotificationCenter.default.removeObserver)
        workspaceObservers.forEach(workspaceNotificationCenter.removeObserver)
        distributedObservers.removeAll()
        localObservers.removeAll()
        workspaceObservers.removeAll()
    }

    func fireScheduledLyricUpdateForTesting() {
        scheduler.lyric.fire(generation: scheduler.lyric.generation)
    }

    func fireScheduledSyncForTesting() {
        scheduler.sync.fire(generation: scheduler.sync.generation)
    }
}
