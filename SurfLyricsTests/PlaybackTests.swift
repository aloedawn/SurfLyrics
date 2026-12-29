import AppKit
import CoreServices
import XCTest
@testable import SurfLyrics

@MainActor
final class PlaybackTests: XCTestCase {
    func testAppleEventClientEncodesFourCharCodesAndDecodesReplyErrors() {
        XCTAssertEqual(AppleEventClient.fourCharCode("getd"), OSType(kAEGetData))
        XCTAssertEqual(AppleEventClient.fourCharCode("setd"), OSType(kAESetData))
        XCTAssertNotNil(AppleEventClient.propertySpecifier(property: AppleEventClient.playerStateProperty))

        // Music.app requires an enumerated key form; a typeType form fails with -1700.
        let trackNameSpecifier = AppleEventClient.currentTrackSpecifier().flatMap {
            AppleEventClient.propertySpecifier(container: $0, property: AppleEventClient.trackNameProperty)
        }
        for specifier in [AppleEventClient.currentTrackSpecifier(), trackNameSpecifier] {
            let keyForm = specifier?
                .coerce(toDescriptorType: DescType(typeAERecord))?
                .forKeyword(AEKeyword(keyAEKeyForm))
            XCTAssertEqual(keyForm?.descriptorType, DescType(typeEnumerated))
            XCTAssertEqual(keyForm?.enumCodeValue, OSType(formPropertyID))
        }

        let successReply = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEAnswer),
            targetDescriptor: .null(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        successReply.setDescriptor(NSAppleEventDescriptor(string: "Track"), forKeyword: AEKeyword(keyDirectObject))
        if case let .success(descriptor) = AppleEventClient.decodeReply(successReply) {
            XCTAssertEqual(descriptor.stringValue, "Track")
        } else {
            XCTFail("Expected success reply")
        }

        let deniedReply = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEAnswer),
            targetDescriptor: .null(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        deniedReply.setDescriptor(NSAppleEventDescriptor(int32: -1743), forKeyword: AEKeyword(keyErrorNumber))
        XCTAssertEqual(
            AppleEventClient.decodeReply(deniedReply),
            .failure(.permissionDenied(-1743))
        )

        let missingReply = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEAnswer),
            targetDescriptor: .null(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        missingReply.setDescriptor(NSAppleEventDescriptor(int32: -1728), forKeyword: AEKeyword(keyErrorNumber))
        XCTAssertEqual(
            AppleEventClient.decodeReply(missingReply),
            .failure(.targetUnavailable(-1728))
        )
    }

    func testAppleEventProbeWorkerUsesFastPathCacheAndInvalidatesOnChangeOrStop() async {
        let sender = FakeAppleEventSender()
        sender.appReplies[AppleEventClient.playerStateProperty] = .success(
            NSAppleEventDescriptor(enumCode: AppleEventClient.playingEnum)
        )
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 12.5)
        )
        sender.trackReplies[AppleEventClient.trackIDProperty] = .success(
            NSAppleEventDescriptor(string: "spotify:track:AbC123xYz")
        )
        sender.trackReplies[AppleEventClient.trackNameProperty] = .success(
            NSAppleEventDescriptor(string: "Track One")
        )
        sender.trackReplies[AppleEventClient.trackArtistProperty] = .success(
            NSAppleEventDescriptor(string: "Artist One")
        )
        sender.trackReplies[AppleEventClient.trackAlbumProperty] = .success(
            NSAppleEventDescriptor(string: "Album One")
        )
        sender.trackReplies[AppleEventClient.trackDurationProperty] = .success(
            NSAppleEventDescriptor(int32: 180_000)
        )
        sender.trackReplies[AppleEventClient.spotifyURLProperty] = .success(
            NSAppleEventDescriptor(string: "https://open.spotify.com/track/AbC123xYz")
        )

        let worker = AppleEventProbeWorker(sender: sender)

        let first = await worker.probe(player: .spotify, pid: 100, forceFullMetadata: true)
        guard case let .track(firstTrack) = first else { return XCTFail("Expected track") }
        XCTAssertEqual(firstTrack.name, "Track One")
        XCTAssertEqual(firstTrack.progressMs, 12_500)
        XCTAssertEqual(sender.recordedProperties.count, 8)

        sender.recordedProperties.removeAll()
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 20.0)
        )
        let fast = await worker.probe(player: .spotify, pid: 100, forceFullMetadata: false)
        guard case let .track(fastTrack) = fast else { return XCTFail("Expected fast-path track") }
        XCTAssertEqual(fastTrack.name, "Track One")
        XCTAssertEqual(fastTrack.progressMs, 20_000)
        XCTAssertEqual(sender.recordedProperties, [
            AppleEventClient.playerStateProperty,
            AppleEventClient.playerPositionProperty,
            AppleEventClient.trackIDProperty,
        ])

        sender.recordedProperties.removeAll()
        sender.trackReplies[AppleEventClient.trackIDProperty] = .success(
            NSAppleEventDescriptor(string: "spotify:track:ZyX987AbC")
        )
        sender.trackReplies[AppleEventClient.spotifyURLProperty] = .success(
            NSAppleEventDescriptor(string: "")
        )
        sender.trackReplies[AppleEventClient.trackNameProperty] = .success(
            NSAppleEventDescriptor(string: "Track Two")
        )
        let changed = await worker.probe(player: .spotify, pid: 100, forceFullMetadata: false)
        guard case let .track(changedTrack) = changed else { return XCTFail("Expected changed track") }
        XCTAssertEqual(changedTrack.name, "Track Two")
        XCTAssertEqual(changedTrack.sourceTrackID, "ZyX987AbC")
        XCTAssertEqual(sender.recordedProperties.count, 8)

        sender.appReplies[AppleEventClient.playerStateProperty] = .success(
            NSAppleEventDescriptor(enumCode: AppleEventClient.stoppedEnum)
        )
        let stopped = await worker.probe(player: .spotify, pid: 100, forceFullMetadata: false)
        guard case .inactive = stopped else { return XCTFail("Expected inactive when stopped") }

        sender.recordedProperties.removeAll()
        sender.appReplies[AppleEventClient.playerStateProperty] = .success(
            NSAppleEventDescriptor(enumCode: AppleEventClient.playingEnum)
        )
        let afterStop = await worker.probe(player: .spotify, pid: 100, forceFullMetadata: false)
        guard case .track = afterStop else { return XCTFail("Expected full probe after stop invalidates cache") }
        XCTAssertEqual(sender.recordedProperties.count, 8)
    }

    func testAppleEventProbeWorkerMapsErrorsAndAppleMusicUnits() async {
        let sender = FakeAppleEventSender()
        sender.appReplies[AppleEventClient.playerStateProperty] = .failure(.permissionDenied(-1743))
        let worker = AppleEventProbeWorker(sender: sender)

        let denied = await worker.probe(player: .appleMusic, pid: 200, forceFullMetadata: true)
        guard case .permissionDenied = denied else { return XCTFail("Expected permissionDenied") }

        sender.appReplies[AppleEventClient.playerStateProperty] = .success(
            NSAppleEventDescriptor(enumCode: AppleEventClient.pausedEnum)
        )
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 12.5)
        )
        sender.trackReplies[AppleEventClient.persistentIDProperty] = .success(
            NSAppleEventDescriptor(string: "HEX1234")
        )
        sender.trackReplies[AppleEventClient.trackNameProperty] = .success(
            NSAppleEventDescriptor(string: "Apple Track")
        )
        sender.trackReplies[AppleEventClient.trackArtistProperty] = .success(
            NSAppleEventDescriptor(string: "Apple Artist")
        )
        sender.trackReplies[AppleEventClient.trackAlbumProperty] = .success(
            NSAppleEventDescriptor(string: "Apple Album")
        )
        sender.trackReplies[AppleEventClient.trackDurationProperty] = .success(
            NSAppleEventDescriptor(double: 180.5)
        )

        let appleResult = await worker.probe(player: .appleMusic, pid: 200, forceFullMetadata: true)
        guard case let .track(appleTrack) = appleResult else { return XCTFail("Expected Apple Music track") }
        XCTAssertNil(appleTrack.sourceTrackID)
        XCTAssertEqual(appleTrack.durationMs, 180_500)
        XCTAssertEqual(appleTrack.progressMs, 12_500)
        XCTAssertFalse(appleTrack.isPlaying)
    }

    func testTrackIdentityPrefersStableSourceIDOverLocalizedMetadata() {
        let localizedTrack = makeTrack(
            source: .spotify,
            isPlaying: true,
            sourceTrackID: "  AbC123xYz  ",
            name: "현지화된 제목",
            artist: "현지화된 가수",
            album: "현지화된 앨범"
        )
        let canonicalTrack = makeTrack(
            source: .spotify,
            isPlaying: true,
            sourceTrackID: "AbC123xYz",
            name: "Canonical Title",
            artist: "Canonical Artist",
            album: "Canonical Album"
        )
        let otherSourceTrack = makeTrack(
            source: .appleMusic,
            isPlaying: true,
            sourceTrackID: "AbC123xYz",
            name: "Canonical Title",
            artist: "Canonical Artist",
            album: "Canonical Album"
        )

        XCTAssertEqual(localizedTrack.identity, canonicalTrack.identity)
        XCTAssertNotEqual(localizedTrack.identity, otherSourceTrack.identity)
    }

    func testTrackIdentityFallsBackToMetadataForMissingOrBlankSourceID() {
        let missingID = makeTrack(source: .spotify, isPlaying: true)
        let blankID = makeTrack(
            source: .spotify,
            isPlaying: true,
            sourceTrackID: " \n "
        )

        XCTAssertEqual(missingID.identity, blankID.identity)
        XCTAssertEqual(
            missingID.identity,
            .metadata(
                source: .spotify,
                itemKind: .track,
                name: "Track",
                artist: "Artist",
                album: "Album",
                durationMs: 180_000
            )
        )
    }

    func testSpotifyTrackIdentityNormalizesTrackURIWithoutChangingIDCase() {
        let identity = SpotifyTrackIdentityParser.parse(
            rawID: "spotify:track:AbC123xYz",
            rawURL: ""
        )

        XCTAssertEqual(identity.trackID, "AbC123xYz")
        XCTAssertEqual(identity.itemKind, .track)
    }

    func testSpotifyTrackIdentityFallsBackToTrackURLAndRejectsNonTrackIdentifiers() {
        let track = SpotifyTrackIdentityParser.parse(
            rawID: "ZyX987AbC",
            rawURL: "https://open.spotify.com/intl-ko/track/ZyX987AbC?si=share"
        )
        let episode = SpotifyTrackIdentityParser.parse(
            rawID: "spotify:episode:Episode123",
            rawURL: "https://open.spotify.com/episode/Episode123"
        )

        XCTAssertEqual(track.trackID, "ZyX987AbC")
        XCTAssertEqual(track.itemKind, .track)
        XCTAssertNil(episode.trackID)
        XCTAssertEqual(episode.itemKind, .episode)
    }

    func testSpotifyTrackIdentityClassifiesLocalTracksAndAdvertisements() {
        let localTrack = SpotifyTrackIdentityParser.parse(
            rawID: "spotify:local:Artist:Album:Track:180",
            rawURL: "spotify:local:Artist:Album:Track:180"
        )
        let advertisement = SpotifyTrackIdentityParser.parse(
            rawID: "spotify:ad:Advertisement123",
            rawURL: ""
        )

        XCTAssertEqual(localTrack.itemKind, .localTrack)
        XCTAssertTrue(localTrack.itemKind.supportsLyricsLookup)
        XCTAssertEqual(advertisement.itemKind, .advertisement)
        XCTAssertFalse(advertisement.itemKind.supportsLyricsLookup)
    }

    func testSpotifyTrackIdentityRejectsMalformedOrConflictingLocalTracks() {
        let malformedTrack = SpotifyTrackIdentityParser.parse(
            rawID: "spotify:local:Artist:Album",
            rawURL: ""
        )
        let conflictingTrack = SpotifyTrackIdentityParser.parse(
            rawID: "spotify:local:Artist:Album:Track:180",
            rawURL: "spotify:local:Artist:Album:Other:180"
        )

        XCTAssertFalse(malformedTrack.itemKind.supportsLyricsLookup)
        XCTAssertFalse(conflictingTrack.itemKind.supportsLyricsLookup)
    }

    func testSpotifyTrackIdentityRejectsBareIDAndConflictingTypedIdentities() {
        let bareID = SpotifyTrackIdentityParser.parse(rawID: "UnTypedBareID123", rawURL: "")
        let conflictingType = SpotifyTrackIdentityParser.parse(
            rawID: "spotify:track:Track123",
            rawURL: "spotify:episode:Episode123"
        )
        let conflictingTrack = SpotifyTrackIdentityParser.parse(
            rawID: "spotify:track:Track123",
            rawURL: "https://open.spotify.com/track/OtherTrack456"
        )
        let conflictingBare = SpotifyTrackIdentityParser.parse(
            rawID: "Track123",
            rawURL: "https://open.spotify.com/track/OtherTrack456"
        )
        let bareEpisode = SpotifyTrackIdentityParser.parse(
            rawID: "0zLhl3WsOCQHbe1BPTiHgr",
            rawURL: "spotify:episode:0zLhl3WsOCQHbe1BPTiHgr"
        )
        let nestedTrackPath = SpotifyTrackIdentityParser.parse(
            rawID: "",
            rawURL: "https://open.spotify.com/embed/track/Track123"
        )

        XCTAssertNil(bareID.trackID)
        XCTAssertFalse(bareID.itemKind.supportsLyricsLookup)
        XCTAssertNil(conflictingType.trackID)
        XCTAssertNil(conflictingTrack.trackID)
        XCTAssertNil(conflictingBare.trackID)
        XCTAssertNil(bareEpisode.trackID)
        XCTAssertNil(nestedTrackPath.trackID)
    }

    func testPreferredPlayingPlayerShortCircuitsOtherProbe() async {
        let probe = StubPlayerProbe(
            running: [.spotify, .appleMusic],
            results: [
                .appleMusic: .track(makeTrack(source: .appleMusic, isPlaying: true)),
                .spotify: .track(makeTrack(source: .spotify, isPlaying: true)),
            ]
        )
        let client = MusicPlaybackClient(playerProbe: probe)

        let result = await client.getCurrentTrack(preferredPlayer: .appleMusic)

        XCTAssertEqual(result.track?.source, .appleMusic)
        XCTAssertEqual(probe.calls, [.appleMusic])
    }

    func testPausedPreferredPlayerFallsBackToPlayingPlayer() async {
        let probe = StubPlayerProbe(
            running: [.spotify, .appleMusic],
            results: [
                .appleMusic: .track(makeTrack(source: .appleMusic, isPlaying: false)),
                .spotify: .track(makeTrack(source: .spotify, isPlaying: true)),
            ]
        )
        let client = MusicPlaybackClient(playerProbe: probe)

        let result = await client.getCurrentTrack(preferredPlayer: .appleMusic)

        XCTAssertEqual(result.track?.source, .spotify)
        XCTAssertEqual(probe.calls, [.appleMusic, .spotify])
    }

    func testUnavailablePreferredPlayerFallsBackToPlayingPlayer() async {
        let probe = StubPlayerProbe(
            running: [.spotify, .appleMusic],
            results: [
                .appleMusic: .inactive,
                .spotify: .track(makeTrack(source: .spotify, isPlaying: true)),
            ]
        )
        let client = MusicPlaybackClient(playerProbe: probe)

        let result = await client.getCurrentTrack(preferredPlayer: .appleMusic)

        XCTAssertEqual(result.track?.source, .spotify)
        XCTAssertEqual(probe.calls, [.appleMusic, .spotify])
    }

    func testRefreshRequestsCoalesceIntoOneTrailingRefresh() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }

        let initialRefreshStarted = await eventually { manager.playbackCallCount == 1 }
        XCTAssertTrue(initialRefreshStarted)

        state.requestPlaybackRefresh(preferredPlayer: .spotify)
        state.requestPlaybackRefresh(preferredPlayer: .appleMusic)
        state.requestPlaybackRefresh(preferredPlayer: .appleMusic)
        XCTAssertEqual(manager.playbackCallCount, 1)

        manager.resolveNextPlayback(with: .init(track: nil, issue: .noRunningPlayers))
        let trailingRefreshStarted = await eventually { manager.playbackCallCount == 2 }
        XCTAssertTrue(trailingRefreshStarted)
        XCTAssertEqual(manager.preferredPlayers, [nil, .appleMusic])

        manager.resolveNextPlayback(with: .init(track: nil, issue: .noRunningPlayers))
        let trailingRefreshFinished = await eventually { manager.pendingPlaybackCount == 0 }
        XCTAssertTrue(trailingRefreshFinished)
        XCTAssertEqual(manager.playbackCallCount, 2)
    }

    func testShutdownCancelsRefreshAndRejectsLaterRequests() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        let refreshStarted = await eventually { manager.playbackCallCount == 1 }
        XCTAssertTrue(refreshStarted)

        state.shutdown()
        state.requestPlaybackRefresh(preferredPlayer: .spotify)
        manager.resolveNextPlayback(with: .init(track: nil, issue: .noRunningPlayers))
        let refreshFinished = await eventually { manager.pendingPlaybackCount == 0 }

        XCTAssertTrue(refreshFinished)
        XCTAssertEqual(manager.playbackCallCount, 1)
        XCTAssertEqual(state.statusText, "")
    }

    func testPlayingRefreshCannotOverwriteNewerPlayerNotification() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }
        _ = await eventually { manager.playbackCallCount == 1 }

        state.requestPlaybackRefresh(preferredPlayer: .spotify)
        state.requestPlaybackRefresh(preferredPlayer: .appleMusic)
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true), issue: nil
        ))
        let trailingStarted = await eventually { manager.playbackCallCount == 2 }
        XCTAssertTrue(trailingStarted)
        XCTAssertEqual(manager.preferredPlayers, [nil, .appleMusic])
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .appleMusic, isPlaying: true), issue: nil
        ))
        _ = await eventually { state.sourceText == "재생 앱: Apple Music" }
        XCTAssertEqual(state.sourceText, "재생 앱: Apple Music")
    }

    func testPausedTrackChangeAndSourceReloadInvalidateCacheAndKeepInactiveCadence() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }
        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true, name: "First"), issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }
        manager.resolveLyrics(forTrackNamed: "First", with: .found(
            Lyrics(lines: [LyricsLine(timeMs: 0, text: "First line")]), source: "First source"
        ))
        _ = await eventually { state.statusText == "First line" }

        state.requestPlaybackRefresh(preferredPlayer: .spotify)
        _ = await eventually { manager.playbackCallCount == 2 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: false, name: "Second"), issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }
        XCTAssertEqual(state.statusText, "♫ Second — Artist")
        XCTAssertEqual(state.sourceText, "재생 앱: Spotify")
        manager.resolveLyrics(forTrackNamed: "Second", with: .found(
            Lyrics(lines: [LyricsLine(timeMs: 0, text: "Second line")]), source: "Second source"
        ))
        _ = await eventually { state.statusText == "Second line" }

        NotificationCenter.default.post(name: .settingsLyricsSourcesChanged, object: nil)
        _ = await eventually { manager.lyricsCallCount == 1 }
        XCTAssertEqual(manager.invalidatedTracks.count, 1)
        XCTAssertEqual(state.statusText, "♫ Second — Artist")
        XCTAssertEqual(state.sourceText, "재생 앱: Spotify")
        manager.resolveLyrics(forTrackNamed: "Second", with: .found(
            Lyrics(lines: [LyricsLine(timeMs: 0, text: "Reloaded line")]), source: "Reloaded source"
        ))
        _ = await eventually { state.statusText == "Reloaded line" }
        XCTAssertEqual(state.statusText, "Reloaded line")
        XCTAssertEqual(state.scheduledSyncInterval, 15.0)
        XCTAssertNil(state.scheduledLyricDate)
        XCTAssertEqual(manager.playbackCallCount, 2)
    }

    func testStaleLyricsCompletionCannotOverwriteNewTrack() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true, name: "Old Track"),
            issue: nil
        ))
        let oldLookupStarted = await eventually { manager.lyricsCallCount == 1 }
        XCTAssertTrue(oldLookupStarted)

        state.requestPlaybackRefresh(preferredPlayer: .appleMusic)
        _ = await eventually { manager.playbackCallCount == 2 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .appleMusic, isPlaying: true, name: "New Track"),
            issue: nil
        ))
        let newLookupStarted = await eventually { manager.lyricsCallCount == 1 }
        XCTAssertTrue(newLookupStarted)

        for _ in 0..<10 { await Task.yield() }
        XCTAssertNotEqual(state.statusText, "Stale lyric")

        manager.resolveLyrics(
            forTrackNamed: "New Track",
            with: .found(Lyrics(lines: [LyricsLine(timeMs: 0, text: "Fresh lyric")]), source: "Test")
        )
        let freshLyricsDisplayed = await eventually { state.statusText == "Fresh lyric" }
        XCTAssertTrue(freshLyricsDisplayed)
    }

    func testLyricsCompletionDoesNotPostponeExistingSyncRefresh() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true),
            issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }
        guard let originalSyncDate = state.scheduledSyncDate else {
            return XCTFail("Expected the initial sync timer to be scheduled")
        }

        manager.resolveLyrics(
            forTrackNamed: "Track",
            with: .found(Lyrics(lines: [
                LyricsLine(timeMs: 1_000, text: "Now"),
                LyricsLine(timeMs: 2_000, text: "Next"),
            ]), source: "Test")
        )

        let lyricsDisplayed = await eventually { state.statusText == "Now" }
        XCTAssertTrue(lyricsDisplayed)
        guard let updatedSyncDate = state.scheduledSyncDate else {
            return XCTFail("Expected sync timer to remain scheduled")
        }
        XCTAssertLessThan(updatedSyncDate, originalSyncDate)
        XCTAssertEqual(state.scheduledSyncInterval ?? -1, 2.0, accuracy: 0.001)
    }

    func testDelayedTimerCallbackCannotCancelReplacement() {
        let timer = PlaybackTimer()
        defer { timer.cancel() }
        timer.schedule(after: 10, tolerance: 0) { XCTFail("Obsolete callback ran") }
        let oldGeneration = timer.generation
        var updates = 0
        timer.schedule(after: 20, tolerance: 0) { updates += 1 }
        let current = timer.generation

        timer.fire(generation: oldGeneration)
        XCTAssertEqual(timer.interval, 20)
        XCTAssertEqual(timer.generation, current)
        XCTAssertEqual(updates, 0)
        timer.fire(generation: current)
        timer.fire(generation: current)
        XCTAssertEqual(updates, 1)
        XCTAssertNil(timer.interval)
    }

    func testActiveClockClampsWithoutAdvancingPauseOrNegativeElapsedTime() {
        let playing = makeTrack(source: .spotify, isPlaying: true, durationMs: 12_000, progressMs: 10_000)
        let clock = PlaybackClock(track: playing, sampledAt: 100)
        XCTAssertEqual(clock.progress(at: 98), 10_000)
        XCTAssertEqual(clock.progress(at: 101.25), 11_250)
        XCTAssertEqual(clock.progress(at: 103), 12_000)
        XCTAssertEqual(clock.progress(at: .infinity), 12_000)
        let paused = makeTrack(source: .spotify, isPlaying: false, progressMs: 10_000)
        XCTAssertEqual(PlaybackClock(track: paused, sampledAt: 100).progress(at: 120), 10_000)
    }

    func testTransientFailureRetriesAtNextDeadlineWithoutRetryingConfirmedMiss() async {
        let manager = ControlledMusicManager()
        var now: TimeInterval = 100
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager, monotonicTime: { now })
        defer { state.shutdown() }
        let result = MusicPlaybackResult(track: makeTrack(source: .spotify, isPlaying: true), issue: nil)
        _ = await eventually { manager.pendingPlaybackCount == 1 }
        manager.resolveNextPlayback(with: result)
        _ = await eventually { manager.lyricsCallCount == 1 }
        manager.resolveLyrics(forTrackNamed: "Track", with: .transientFailure)
        let waiting = await eventually { state.scheduledSyncInterval == 15 }
        XCTAssertTrue(waiting)

        now = 129
        state.fireScheduledSyncForTesting()
        _ = await eventually { manager.pendingPlaybackCount == 1 }
        manager.resolveNextPlayback(with: result)
        let shortened = await eventually { state.scheduledSyncInterval == 1 }
        XCTAssertTrue(shortened)
        XCTAssertEqual(manager.lyricsCallCount, 0)
        XCTAssertNil(state.scheduledLyricDate)

        now = 130
        state.fireScheduledSyncForTesting()
        _ = await eventually { manager.pendingPlaybackCount == 1 }
        manager.resolveNextPlayback(with: result)
        let retried = await eventually { manager.lyricsCallCount == 1 }
        XCTAssertTrue(retried)
        manager.resolveLyrics(forTrackNamed: "Track", with: .notFound)
        _ = await eventually { state.scheduledSyncInterval == 15 }

        now = 190
        state.fireScheduledSyncForTesting()
        _ = await eventually { manager.pendingPlaybackCount == 1 }
        manager.resolveNextPlayback(with: result)
        let didNotRetry = await eventually { state.scheduledSyncInterval == 15 }
        XCTAssertTrue(didNotRetry)
        XCTAssertEqual(manager.lyricsCallCount, 0)
    }

    func testScheduledLyricTimerAdvancesDisplayWithoutPlaybackIPC() async {
        let manager = ControlledMusicManager()
        var now: TimeInterval = 100.0
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager, monotonicTime: { now })
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true),
            issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }
        manager.resolveLyrics(
            forTrackNamed: "Track",
            with: .found(Lyrics(lines: [
                LyricsLine(timeMs: 1_000, text: "Now"),
                LyricsLine(timeMs: 2_000, text: "Next"),
            ]), source: "Test")
        )
        _ = await eventually { state.statusText == "Now" }
        XCTAssertEqual(state.scheduledLyricInterval ?? -1, 1.0, accuracy: 0.001)

        now = 101.0
        state.fireScheduledLyricUpdateForTesting()

        XCTAssertEqual(state.statusText, "Next")
        XCTAssertEqual(manager.playbackCallCount, 1)
        XCTAssertNil(state.scheduledLyricDate)

        state.fireScheduledSyncForTesting()
        let syncStarted = await eventually { manager.playbackCallCount == 2 }
        XCTAssertTrue(syncStarted)
        XCTAssertEqual(manager.probeModes, [.fullMetadata, .positionOnly(expectedProgressMs: 2_000)])
    }

    func testIntroSchedulesLyricTimerAndAccountsForFetchElapsedTime() async {
        let manager = ControlledMusicManager()
        var now: TimeInterval = 50.0
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager, monotonicTime: { now })
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true, progressMs: 500),
            issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }

        now = 50.5
        manager.resolveLyrics(
            forTrackNamed: "Track",
            with: .found(Lyrics(lines: [
                LyricsLine(timeMs: 2_500, text: "First line"),
            ]), source: "Test")
        )

        let scheduled = await eventually { state.scheduledLyricDate != nil }
        XCTAssertTrue(scheduled)
        XCTAssertEqual(state.statusText, "♫ Track — Artist")
        XCTAssertEqual(state.scheduledLyricInterval ?? -1, 1.5, accuracy: 0.001)

        now = 52.0
        state.fireScheduledLyricUpdateForTesting()
        XCTAssertEqual(state.statusText, "First line")
        let piggybackStarted = await eventually { manager.playbackCallCount == 2 }
        XCTAssertTrue(piggybackStarted)
        XCTAssertEqual(manager.probeModes, [.fullMetadata, .positionOnly(expectedProgressMs: 2_500)])
    }

    func testLocalizedMissRetriesChangedMetadataForSameSourceID() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(
                source: .spotify,
                isPlaying: true,
                sourceTrackID: "StableTrack123",
                name: "현지화된 제목",
                artist: "현지화된 가수"
            ),
            issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }
        manager.resolveLyrics(forTrackNamed: "현지화된 제목", with: .notFound)
        _ = await eventually { state.scheduledSyncInterval == 15.0 }

        state.requestPlaybackRefresh(preferredPlayer: .spotify)
        _ = await eventually { manager.playbackCallCount == 2 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(
                source: .spotify,
                isPlaying: true,
                sourceTrackID: "StableTrack123",
                name: "Canonical Title",
                artist: "Canonical Artist"
            ),
            issue: nil
        ))
        let metadataUpdated = await eventually { state.statusText.contains("Canonical Title") }
        let canonicalLookupStarted = await eventually { manager.lyricsCallCount == 1 }

        XCTAssertTrue(metadataUpdated)
        XCTAssertTrue(canonicalLookupStarted)

        manager.resolveLyrics(
            forTrackNamed: "Canonical Title",
            with: .found(Lyrics(lines: [LyricsLine(timeMs: 0, text: "Recovered")]), source: "Test")
        )
        let recoveredLyricsDisplayed = await eventually { state.statusText == "Recovered" }
        XCTAssertTrue(recoveredLyricsDisplayed)
    }

    func testSuccessfulLyricsStayLoadedAcrossMetadataChangeForSameSourceID() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(
                source: .spotify,
                isPlaying: true,
                sourceTrackID: "StableTrack123",
                name: "Localized Title"
            ),
            issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }
        manager.resolveLyrics(
            forTrackNamed: "Localized Title",
            with: .found(Lyrics(lines: [LyricsLine(timeMs: 0, text: "Found")]), source: "Test")
        )
        _ = await eventually { state.statusText == "Found" }

        state.requestPlaybackRefresh(preferredPlayer: .spotify)
        _ = await eventually { manager.playbackCallCount == 2 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(
                source: .spotify,
                isPlaying: true,
                sourceTrackID: "StableTrack123",
                name: "Canonical Title"
            ),
            issue: nil
        ))
        let playbackFinished = await eventually { manager.pendingPlaybackCount == 0 }

        XCTAssertTrue(playbackFinished)
        XCTAssertEqual(state.statusText, "Found")
        XCTAssertEqual(manager.lyricsCallCount, 0)
    }

    func testEpisodePlaybackDoesNotStartLyricsLookupAndUsesSlowSyncCadence() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(
                source: .spotify,
                isPlaying: true,
                itemKind: .episode,
                name: "Podcast Episode",
                durationMs: 1_800_000
            ),
            issue: nil
        ))
        let playbackFinished = await eventually { manager.pendingPlaybackCount == 0 }
        for _ in 0..<10 { await Task.yield() }

        XCTAssertTrue(playbackFinished)
        XCTAssertEqual(manager.lyricsCallCount, 0)
        XCTAssertEqual(state.scheduledSyncInterval, 15.0)
        XCTAssertEqual(state.scheduledSyncTolerance ?? -1, 2.0, accuracy: 0.001)
        XCTAssertNil(state.scheduledLyricDate)
    }

    func testEpisodeTransitionCancelsPreviousTrackLyricsLookup() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true, name: "Track A"),
            issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }

        state.requestPlaybackRefresh(preferredPlayer: .spotify)
        _ = await eventually { manager.playbackCallCount == 2 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(
                source: .spotify,
                isPlaying: true,
                itemKind: .episode,
                name: "Podcast"
            ),
            issue: nil
        ))
        let pendingLyricsCancelled = await eventually { manager.lyricsCallCount == 0 }

        XCTAssertTrue(pendingLyricsCancelled)
    }

    func testStartingWhilePausedFetchesLyricsWithoutResumingPlayback() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }
        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(track: makeTrack(source: .spotify, isPlaying: false), issue: nil))
        let lookupStarted = await eventually { manager.lyricsCallCount == 1 }
        XCTAssertTrue(lookupStarted)
        manager.resolveLyrics(forTrackNamed: "Track", with: .found(
            Lyrics(lines: [LyricsLine(timeMs: 0, text: "Paused line")]), source: "Spotify 클라이언트"
        ))
        let displayed = await eventually { state.statusText == "Paused line" }
        XCTAssertTrue(displayed)
        XCTAssertEqual(state.scheduledSyncInterval, 15.0)
        XCTAssertNil(state.scheduledLyricDate)
    }

    func testInstrumentalGapUsesIdleIconAndSeekingRestoresLyrics() async {
        let manager = ControlledMusicManager()
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager)
        defer { state.shutdown() }
        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(track: makeTrack(source: .spotify, isPlaying: true), issue: nil))
        _ = await eventually { manager.lyricsCallCount == 1 }
        manager.resolveLyrics(forTrackNamed: "Track", with: .found(Lyrics(lines: [
            LyricsLine(timeMs: 1_000, text: "♪"),
            LyricsLine(timeMs: 2_000, text: "Voice resumes"),
        ]), source: "Spotify 클라이언트"))
        let gapDisplayed = await eventually { state.statusText == "" && state.sourceText?.contains("Spotify 클라이언트") == true }
        XCTAssertTrue(gapDisplayed)
        XCTAssertEqual(state.scheduledLyricInterval ?? -1, 1.0, accuracy: 0.05)
        XCTAssertEqual(state.scheduledSyncInterval ?? -1, 2.0, accuracy: 0.001)

        state.requestPlaybackRefresh(preferredPlayer: .spotify)
        _ = await eventually { manager.playbackCallCount == 2 }
        let soughtTrack = MusicTrack(source: .spotify, name: "Track", artist: "Artist", album: "Album",
            durationMs: 180_000, progressMs: 3_000, isPlaying: false)
        manager.resolveNextPlayback(with: .init(track: soughtTrack, issue: nil))
        let voiceDisplayed = await eventually { state.statusText == "Voice resumes" }
        XCTAssertTrue(voiceDisplayed)
        XCTAssertEqual(state.sourceText, "재생 앱: Spotify\n가사 소스: Spotify 클라이언트")
    }

    func testZeroWakeupIdleMissingLyricsSyncedLyricsAndEndOfTrackCadence() async {
        let workspaceCenter = NotificationCenter()
        let idleManager = ControlledMusicManager()
        let idleState = AppState(
            preferences: isolatedPreferences(),
            musicManager: idleManager,
            workspaceNotificationCenter: workspaceCenter
        )
        _ = await eventually { idleManager.playbackCallCount == 1 }
        idleManager.resolveNextPlayback(with: .init(track: nil, issue: .noRunningPlayers))
        let settled = await eventually { idleManager.pendingPlaybackCount == 0 }
        XCTAssertTrue(settled)
        XCTAssertEqual(idleState.statusText, "")
        XCTAssertNil(idleState.scheduledSyncDate)
        XCTAssertNil(idleState.scheduledLyricDate)

        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        let wakeRefreshed = await eventually { idleManager.playbackCallCount == 2 }
        XCTAssertTrue(wakeRefreshed)
        idleManager.resolveNextPlayback(with: .init(track: nil, issue: .unavailable("stopped")))
        let stoppedScheduled = await eventually { idleState.scheduledSyncInterval == 15.0 }
        XCTAssertTrue(stoppedScheduled)
        XCTAssertEqual(idleState.scheduledSyncTolerance ?? -1, 5.0, accuracy: 0.001)
        idleState.shutdown()

        let missingManager = ControlledMusicManager()
        let missingState = AppState(preferences: isolatedPreferences(), musicManager: missingManager)
        _ = await eventually { missingManager.playbackCallCount == 1 }
        missingManager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true),
            issue: nil
        ))
        _ = await eventually { missingManager.lyricsCallCount == 1 }
        missingManager.resolveLyrics(forTrackNamed: "Track", with: .notFound)
        let missingScheduled = await eventually { missingState.scheduledSyncInterval == 15.0 }
        XCTAssertTrue(missingScheduled)
        XCTAssertEqual(missingState.scheduledSyncTolerance ?? -1, 2.0, accuracy: 0.001)
        XCTAssertNil(missingState.scheduledLyricDate)
        missingState.shutdown()

        let syncedManager = ControlledMusicManager()
        // A fixed clock keeps the exact 0.5s lyric interval independent of wall-clock time spent
        // between the playback anchor and the lyric scheduling.
        let syncedState = AppState(
            preferences: isolatedPreferences(),
            musicManager: syncedManager,
            monotonicTime: { 100.0 }
        )
        _ = await eventually { syncedManager.playbackCallCount == 1 }
        syncedManager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true),
            issue: nil
        ))
        _ = await eventually { syncedManager.lyricsCallCount == 1 }
        syncedManager.resolveLyrics(
            forTrackNamed: "Track",
            with: .found(Lyrics(lines: [
                LyricsLine(timeMs: 1_000, text: "Now"),
                LyricsLine(timeMs: 1_500, text: "Next"),
            ]), source: "Test")
        )
        let lyricScheduled = await eventually { syncedState.scheduledLyricInterval == 0.5 }
        XCTAssertTrue(lyricScheduled)
        XCTAssertEqual(syncedState.scheduledLyricTolerance ?? -1, 0.03, accuracy: 0.001)
        XCTAssertEqual(syncedState.scheduledSyncInterval ?? -1, 2.0, accuracy: 0.001)
        XCTAssertEqual(syncedState.scheduledSyncTolerance ?? -1, 0.4, accuracy: 0.001)
        syncedState.shutdown()
    }

    func testAppleEventProbeWorkerPositionOnlyFastPathSeekStallTrackChangeAndEndOfTrack() async {
        let sender = FakeAppleEventSender()
        sender.appReplies[AppleEventClient.playerStateProperty] = .success(
            NSAppleEventDescriptor(enumCode: AppleEventClient.playingEnum)
        )
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 35.0)
        )
        sender.trackReplies[AppleEventClient.trackIDProperty] = .success(
            NSAppleEventDescriptor(string: "spotify:track:AbC123xYz")
        )
        sender.trackReplies[AppleEventClient.trackNameProperty] = .success(
            NSAppleEventDescriptor(string: "Track One")
        )
        sender.trackReplies[AppleEventClient.trackArtistProperty] = .success(
            NSAppleEventDescriptor(string: "Artist One")
        )
        sender.trackReplies[AppleEventClient.trackAlbumProperty] = .success(
            NSAppleEventDescriptor(string: "Album One")
        )
        sender.trackReplies[AppleEventClient.trackDurationProperty] = .success(
            NSAppleEventDescriptor(int32: 180_000)
        )
        sender.trackReplies[AppleEventClient.spotifyURLProperty] = .success(
            NSAppleEventDescriptor(string: "https://open.spotify.com/track/AbC123xYz")
        )

        let worker = AppleEventProbeWorker(sender: sender)

        let initial = await worker.probe(player: .spotify, pid: 100, mode: .fullMetadata)
        guard case .track = initial else { return XCTFail("Expected initial track") }
        XCTAssertEqual(sender.recordedProperties.count, 8)

        // Normal playback: 1-AE positionOnly fast path.
        sender.recordedProperties.removeAll()
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 37.0)
        )
        let fastHit = await worker.probe(
            player: .spotify,
            pid: 100,
            mode: .positionOnly(expectedProgressMs: 37_200)
        )
        guard case let .track(fastTrack) = fastHit else { return XCTFail("Expected fast-path track") }
        XCTAssertEqual(fastTrack.progressMs, 37_000)
        XCTAssertTrue(fastTrack.isPlaying)
        XCTAssertEqual(sender.recordedProperties, [AppleEventClient.playerPositionProperty])

        // Seek jump (37s -> 66s): falls through to 3-AE check reusing prefetched pPos.
        sender.recordedProperties.removeAll()
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 66.0)
        )
        let seekHit = await worker.probe(
            player: .spotify,
            pid: 100,
            mode: .positionOnly(expectedProgressMs: 39_000)
        )
        guard case let .track(soughtTrack) = seekHit else { return XCTFail("Expected sought track") }
        XCTAssertEqual(soughtTrack.progressMs, 66_000)
        XCTAssertEqual(sender.recordedProperties, [
            AppleEventClient.playerPositionProperty,
            AppleEventClient.playerStateProperty,
            AppleEventClient.trackIDProperty,
        ])

        // Subsequent poll resumes 1-AE fast path anchored at 66s.
        sender.recordedProperties.removeAll()
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 68.0)
        )
        let afterSeek = await worker.probe(
            player: .spotify,
            pid: 100,
            mode: .positionOnly(expectedProgressMs: 68_100)
        )
        guard case let .track(afterSeekTrack) = afterSeek else { return XCTFail("Expected fast path after seek") }
        XCTAssertEqual(afterSeekTrack.progressMs, 68_000)
        XCTAssertEqual(sender.recordedProperties, [AppleEventClient.playerPositionProperty])

        // Near end of track (within 1.5s of 180s): falls through to 3-AE check.
        sender.recordedProperties.removeAll()
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 179.0)
        )
        let nearEnd = await worker.probe(
            player: .spotify,
            pid: 100,
            mode: .positionOnly(expectedProgressMs: 179_000)
        )
        guard case .track = nearEnd else { return XCTFail("Expected near-end track") }
        XCTAssertEqual(sender.recordedProperties, [
            AppleEventClient.playerPositionProperty,
            AppleEventClient.playerStateProperty,
            AppleEventClient.trackIDProperty,
        ])

        // Stall / missed pause: position unchanged after >= 1.1s falls through and updates cached isPlaying = false.
        sender.recordedProperties.removeAll()
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 179.0)
        )
        sender.appReplies[AppleEventClient.playerStateProperty] = .success(
            NSAppleEventDescriptor(enumCode: AppleEventClient.pausedEnum)
        )
        let stalledPause = await worker.probe(
            player: .spotify,
            pid: 100,
            mode: .positionOnly(expectedProgressMs: 180_500)
        )
        guard case let .track(pausedTrack) = stalledPause else { return XCTFail("Expected paused track") }
        XCTAssertFalse(pausedTrack.isPlaying)
        XCTAssertEqual(sender.recordedProperties, [
            AppleEventClient.playerPositionProperty,
            AppleEventClient.playerStateProperty,
            AppleEventClient.trackIDProperty,
        ])

        // While paused, positionOnly skips 1-AE fast path and checks state directly.
        sender.recordedProperties.removeAll()
        let stillPaused = await worker.probe(
            player: .spotify,
            pid: 100,
            mode: .positionOnly(expectedProgressMs: 180_500)
        )
        guard case let .track(stillPausedTrack) = stillPaused else { return XCTFail("Expected still paused") }
        XCTAssertFalse(stillPausedTrack.isPlaying)
        XCTAssertEqual(sender.recordedProperties, [
            AppleEventClient.playerStateProperty,
            AppleEventClient.playerPositionProperty,
            AppleEventClient.trackIDProperty,
        ])

        // Resume playing, then missed-notification track change (drift + new track ID) fetches full metadata reusing prefetched pPos.
        sender.appReplies[AppleEventClient.playerStateProperty] = .success(
            NSAppleEventDescriptor(enumCode: AppleEventClient.playingEnum)
        )
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 10.0)
        )
        _ = await worker.probe(player: .spotify, pid: 100, mode: .trackAndState)

        sender.recordedProperties.removeAll()
        sender.appReplies[AppleEventClient.playerPositionProperty] = .success(
            NSAppleEventDescriptor(double: 1.5)
        )
        sender.trackReplies[AppleEventClient.trackIDProperty] = .success(
            NSAppleEventDescriptor(string: "spotify:track:ZyX987AbC")
        )
        sender.trackReplies[AppleEventClient.spotifyURLProperty] = .success(
            NSAppleEventDescriptor(string: "")
        )
        sender.trackReplies[AppleEventClient.trackNameProperty] = .success(
            NSAppleEventDescriptor(string: "Track Two")
        )
        let changed = await worker.probe(
            player: .spotify,
            pid: 100,
            mode: .positionOnly(expectedProgressMs: 12_000)
        )
        guard case let .track(changedTrack) = changed else { return XCTFail("Expected new track") }
        XCTAssertEqual(changedTrack.name, "Track Two")
        XCTAssertEqual(changedTrack.progressMs, 1_500)
        XCTAssertEqual(sender.recordedProperties.count, 8)
        XCTAssertEqual(sender.recordedProperties.first, AppleEventClient.playerPositionProperty)

        // Stopped / missing playerPosition object returns inactive and clears cache.
        sender.recordedProperties.removeAll()
        sender.appReplies[AppleEventClient.playerPositionProperty] = .failure(.targetUnavailable(-1728))
        sender.appReplies[AppleEventClient.playerStateProperty] = .success(
            NSAppleEventDescriptor(enumCode: AppleEventClient.stoppedEnum)
        )
        let stopped = await worker.probe(
            player: .spotify,
            pid: 100,
            mode: .positionOnly(expectedProgressMs: 3_500)
        )
        guard case .inactive = stopped else { return XCTFail("Expected inactive when stopped") }
    }

    func testMusicPlaybackClientDowngradesPositionOnlyForFallbackPlayer() async {
        let probe = StubPlayerProbe(
            running: [.spotify, .appleMusic],
            results: [
                .spotify: .inactive,
                .appleMusic: .track(makeTrack(source: .appleMusic, isPlaying: true)),
            ]
        )
        let client = MusicPlaybackClient(playerProbe: probe)

        let result = await client.getCurrentTrack(
            preferredPlayer: .spotify,
            probeMode: .positionOnly(expectedProgressMs: 42_000)
        )

        XCTAssertEqual(result.track?.source, .appleMusic)
        XCTAssertEqual(probe.calls, [.spotify, .appleMusic])
        XCTAssertEqual(probe.probeModes, [
            .positionOnly(expectedProgressMs: 42_000),
            .trackAndState,
        ])
    }

    func testAppStateSeekUpdatesLyricsViaSyncAndPiggybackAndMergesProbeModes() async {
        let manager = ControlledMusicManager()
        var now: TimeInterval = 200.0
        let state = AppState(preferences: isolatedPreferences(), musicManager: manager, monotonicTime: { now })
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true, durationMs: 180_000, progressMs: 35_000),
            issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }
        manager.resolveLyrics(
            forTrackNamed: "Track",
            with: .found(Lyrics(lines: [
                LyricsLine(timeMs: 30_000, text: "Line at 30s"),
                LyricsLine(timeMs: 38_000, text: "Line at 38s"),
                LyricsLine(timeMs: 65_000, text: "Line at 65s"),
                LyricsLine(timeMs: 70_000, text: "Line at 70s"),
            ]), source: "Test")
        )
        _ = await eventually { state.statusText == "Line at 30s" }

        // Lyric transition after >= 1.5s piggybacks positionOnly and picks up seek (38s -> 66s).
        now = 203.0
        state.fireScheduledLyricUpdateForTesting()
        XCTAssertEqual(state.statusText, "Line at 38s")
        let piggybacked = await eventually { manager.playbackCallCount == 2 }
        XCTAssertTrue(piggybacked)
        XCTAssertEqual(manager.probeModes.last, .positionOnly(expectedProgressMs: 38_000))

        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true, durationMs: 180_000, progressMs: 66_000),
            issue: nil
        ))
        let jumpedTo65 = await eventually { state.statusText == "Line at 65s" }
        XCTAssertTrue(jumpedTo65)
        XCTAssertEqual(state.scheduledLyricInterval ?? -1, 4.0, accuracy: 0.001)

        // End of track (< 8s remaining) uses trackAndState instead of positionOnly.
        now = 204.0
        state.fireScheduledSyncForTesting()
        _ = await eventually { manager.playbackCallCount == 3 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true, durationMs: 180_000, progressMs: 175_000),
            issue: nil
        ))
        let endOfTrackScheduled = await eventually { (state.scheduledSyncInterval ?? 0) > 4.0 }
        XCTAssertTrue(endOfTrackScheduled)
        state.fireScheduledSyncForTesting()
        let endOfTrackSyncStarted = await eventually { manager.playbackCallCount == 4 }
        XCTAssertTrue(endOfTrackSyncStarted)
        XCTAssertEqual(manager.probeModes.last, .trackAndState)

        // Coalescing preserves fullMetadata when a trailing notification arrives while trackAndState is in flight.
        state.requestPlaybackRefresh(preferredPlayer: .spotify, probeMode: .fullMetadata)
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .spotify, isPlaying: true, durationMs: 180_000, progressMs: 176_000),
            issue: nil
        ))
        let trailingFullStarted = await eventually { manager.playbackCallCount == 5 }
        XCTAssertTrue(trailingFullStarted)
        XCTAssertEqual(manager.probeModes.last, .fullMetadata)
        manager.resolveNextPlayback(with: .init(track: nil, issue: .noRunningPlayers))
        _ = await eventually { manager.pendingPlaybackCount == 0 }
    }

    func testDisplayModeChangeNotificationUpdatesStatusTextAcrossAllModes() async {
        let suite = "PlaybackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let preferences = AppPreferences(defaults: defaults)
        let manager = ControlledMusicManager()
        let state = AppState(preferences: preferences, musicManager: manager)
        defer { state.shutdown() }

        _ = await eventually { manager.playbackCallCount == 1 }
        manager.resolveNextPlayback(with: .init(
            track: makeTrack(source: .appleMusic, isPlaying: true, name: "Track", artist: "Artist"),
            issue: nil
        ))
        _ = await eventually { manager.lyricsCallCount == 1 }
        manager.resolveLyrics(forTrackNamed: "Track", with: .notFound)
        let initialRendered = await eventually { state.statusText == "♫ Track — Artist" }
        XCTAssertTrue(initialRendered)

        defaults.set(DisplayMode.trackOnly.rawValue, forKey: AppPreferenceKey.displayMode)
        NotificationCenter.default.post(name: .settingsDisplayModeChanged, object: nil)
        let trackOnlyRendered = await eventually { state.statusText == "♫ Track" }
        XCTAssertTrue(trackOnlyRendered)

        defaults.set(DisplayMode.artistOnly.rawValue, forKey: AppPreferenceKey.displayMode)
        NotificationCenter.default.post(name: .settingsDisplayModeChanged, object: nil)
        let artistOnlyRendered = await eventually { state.statusText == "♫ Artist" }
        XCTAssertTrue(artistOnlyRendered)

        defaults.set(DisplayMode.trackAndArtist.rawValue, forKey: AppPreferenceKey.displayMode)
        NotificationCenter.default.post(name: .settingsDisplayModeChanged, object: nil)
        let restoredRendered = await eventually { state.statusText == "♫ Track — Artist" }
        XCTAssertTrue(restoredRendered)
    }

    private func eventually(
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        for _ in 0..<1_000 {
            if condition() { return true }
            await Task.yield()
        }
        return false
    }

    // AppState must not read the host app's real display preferences (e.g. artistOnly).
    private func isolatedPreferences() -> AppPreferences {
        let suite = "PlaybackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppPreferences(defaults: defaults)
    }

    private func makeTrack(
        source: MusicPlayer,
        isPlaying: Bool,
        sourceTrackID: String? = nil,
        itemKind: PlaybackItemKind = .track,
        name: String = "Track",
        artist: String = "Artist",
        album: String = "Album",
        durationMs: Int = 180_000,
        progressMs: Int = 1_000
    ) -> MusicTrack {
        MusicTrack(
            source: source,
            sourceTrackID: sourceTrackID,
            itemKind: itemKind,
            name: name,
            artist: artist,
            album: album,
            durationMs: durationMs,
            progressMs: progressMs,
            isPlaying: isPlaying
        )
    }
}

private final class FakeAppleEventSender: AppleEventQuerySending, @unchecked Sendable {
    var appReplies: [OSType: Result<NSAppleEventDescriptor, AppleEventError>] = [:]
    var trackReplies: [OSType: Result<NSAppleEventDescriptor, AppleEventError>] = [:]
    var currentTrackExistsResult: Result<Void, AppleEventError> = .success(())
    var recordedProperties: [OSType] = []

    func getApplicationProperty(
        _ property: OSType,
        pid: pid_t
    ) -> Result<NSAppleEventDescriptor, AppleEventError> {
        recordedProperties.append(property)
        return appReplies[property] ?? .failure(.targetUnavailable(-1728))
    }

    func getTrackProperty(
        _ property: OSType,
        pid: pid_t
    ) -> Result<NSAppleEventDescriptor, AppleEventError> {
        recordedProperties.append(property)
        return trackReplies[property] ?? .failure(.targetUnavailable(-1728))
    }

    func checkCurrentTrackExists(pid: pid_t) -> Result<Void, AppleEventError> {
        currentTrackExistsResult
    }
}

@MainActor
private final class StubPlayerProbe: MusicPlayerProbing {
    let running: Set<MusicPlayer>
    let results: [MusicPlayer: TrackProbeResult]
    private(set) var calls: [MusicPlayer] = []
    private(set) var probeModes: [PlaybackProbeMode] = []

    init(running: Set<MusicPlayer>, results: [MusicPlayer: TrackProbeResult]) {
        self.running = running
        self.results = results
    }

    func runningPlayers() -> Set<MusicPlayer> {
        running
    }

    func probe(_ player: MusicPlayer, probeMode: PlaybackProbeMode) async -> TrackProbeResult {
        calls.append(player)
        probeModes.append(probeMode)
        return results[player] ?? .inactive
    }
}

@MainActor
private final class ControlledMusicManager: MusicManaging {
    private(set) var preferredPlayers: [MusicPlayer?] = []
    private(set) var probeModes: [PlaybackProbeMode] = []
    private(set) var invalidatedTracks: [MusicTrack] = []
    private(set) var endpointInvalidationCount = 0
    private var playbackContinuations: [CheckedContinuation<MusicPlaybackResult, Never>] = []
    private var lyricsContinuations: [(
        track: MusicTrack,
        continuation: CheckedContinuation<LyricsResolution, Never>
    )] = []

    var playbackCallCount: Int { preferredPlayers.count }
    var pendingPlaybackCount: Int { playbackContinuations.count }
    var lyricsCallCount: Int { lyricsContinuations.count }

    func getCurrentTrack(
        preferredPlayer: MusicPlayer?,
        probeMode: PlaybackProbeMode
    ) async -> MusicPlaybackResult {
        preferredPlayers.append(preferredPlayer)
        probeModes.append(probeMode)
        return await withCheckedContinuation { continuation in
            playbackContinuations.append(continuation)
        }
    }

    func getLyrics(for track: MusicTrack) async -> LyricsResolution {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lyricsContinuations.append((track, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self,
                    let index = lyricsContinuations.firstIndex(where: { $0.track == track })
                else {
                    return
                }
                lyricsContinuations.remove(at: index).continuation.resume(returning: .notFound)
            }
        }
    }

    func invalidateLyricsCache(for track: MusicTrack) {
        invalidatedTracks.append(track)
    }

    func invalidateSpotifyEndpoint() {
        endpointInvalidationCount += 1
    }

    func resolveNextPlayback(with result: MusicPlaybackResult) {
        guard !playbackContinuations.isEmpty else {
            XCTFail("No pending playback refresh")
            return
        }
        playbackContinuations.removeFirst().resume(returning: result)
    }

    func resolveLyrics(forTrackNamed name: String, with result: LyricsResolution) {
        guard let index = lyricsContinuations.firstIndex(where: { $0.track.name == name }) else {
            XCTFail("No pending lyrics request for \(name)")
            return
        }
        lyricsContinuations.remove(at: index).continuation.resume(returning: result)
    }
}
