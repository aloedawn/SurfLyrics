import Foundation
import XCTest
@testable import SurfLyrics

@MainActor
final class LyricsCacheTests: XCTestCase {
    func testFoundValueIsCachedAndLeastRecentlyUsedEntryIsEvicted() async {
        let cache = LyricsCache(capacity: 2)
        let track1 = makeTrack(name: "One")
        let track2 = makeTrack(name: "Two")
        let track3 = makeTrack(name: "Three")
        let key1 = LyricsCacheKey(provider: .lrclib, track: track1)
        let key2 = LyricsCacheKey(provider: .lrclib, track: track2)
        let key3 = LyricsCacheKey(provider: .lrclib, track: track3)
        var loads = 0

        _ = await cache.value(for: key1) { loads += 1; return self.found("One") }
        _ = await cache.value(for: key2) { loads += 1; return self.found("Two") }
        _ = await cache.value(for: key1) { loads += 1; return self.found("Wrong") }
        _ = await cache.value(for: key3) { loads += 1; return self.found("Three") }
        _ = await cache.value(for: key2) { loads += 1; return self.found("Two again") }

        XCTAssertEqual(loads, 4)
    }

    func testNegativeCacheExpiresAndTransientFailuresAreNeverCached() async {
        var currentDate = Date(timeIntervalSince1970: 1_000)
        let cache = LyricsCache(negativeTTL: 300, now: { currentDate })
        let key = LyricsCacheKey(provider: .lrclib, track: makeTrack(name: "Missing"))
        var loads = 0

        _ = await cache.value(for: key) { loads += 1; return .notFound }
        _ = await cache.value(for: key) { loads += 1; return .found(Lyrics(lines: [])) }
        XCTAssertEqual(loads, 1)

        currentDate.addTimeInterval(301)
        _ = await cache.value(for: key) { loads += 1; return .transientFailure }
        _ = await cache.value(for: key) { loads += 1; return .transientFailure }
        XCTAssertEqual(loads, 3)
    }

    func testMetadataCacheSeparatesPlaybackItemKinds() async {
        let cache = LyricsCache()
        let regularKey = LyricsCacheKey(
            provider: .lrclib,
            track: makeTrack(name: "Shared")
        )
        let localKey = LyricsCacheKey(
            provider: .lrclib,
            track: MusicTrack(
                source: .spotify,
                itemKind: .localTrack,
                name: "Shared",
                artist: "Artist",
                album: "Album",
                durationMs: 180_000,
                progressMs: 0,
                isPlaying: true
            )
        )
        var loads = 0

        _ = await cache.value(for: regularKey) {
            loads += 1
            return self.found("Regular")
        }
        let local = await cache.value(for: localKey) {
            loads += 1
            return self.found("Local")
        }

        XCTAssertEqual(local, found("Local"))
        XCTAssertEqual(loads, 2)
    }

    func testConcurrentRequestsShareOneLoader() async {
        let cache = LyricsCache()
        let key = LyricsCacheKey(provider: .lrclib, track: makeTrack(name: "Shared"))
        var loaderCount = 0
        var continuation: CheckedContinuation<LyricsFetchResult, Never>?

        let first = Task {
            await cache.value(for: key) {
                loaderCount += 1
                return await withCheckedContinuation { continuation = $0 }
            }
        }
        let loaderStarted = await eventually { continuation != nil }
        XCTAssertTrue(loaderStarted)

        let second = Task {
            await cache.value(for: key) {
                loaderCount += 1
                return self.found("Duplicate")
            }
        }
        await Task.yield()
        XCTAssertEqual(loaderCount, 1)

        continuation?.resume(returning: found("Shared"))
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertEqual(firstResult, found("Shared"))
        XCTAssertEqual(secondResult, found("Shared"))
    }

    func testCancellingLookupCancelsInFlightLoader() async {
        let cache = LyricsCache()
        let key = LyricsCacheKey(provider: .lrclib, track: makeTrack(name: "Cancelled"))
        var loaderStarted = false
        var loaderObservedCancellation = false

        let lookup = Task {
            await cache.value(for: key) {
                loaderStarted = true
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    return self.found("Too late")
                } catch {
                    loaderObservedCancellation = Task.isCancelled
                    return .transientFailure
                }
            }
        }
        let started = await eventually { loaderStarted }
        XCTAssertTrue(started)

        lookup.cancel()
        let result = await lookup.value

        XCTAssertEqual(result, .transientFailure)
        XCTAssertTrue(loaderObservedCancellation)
    }

    func testCancellingOneWaiterKeepsSharedLoaderRunning() async {
        let cache = LyricsCache()
        let key = LyricsCacheKey(provider: .lrclib, track: makeTrack(name: "Shared"))
        var loaderStarted = false
        var loaderObservedCancellation = false
        var loaderCount = 0

        let first = Task {
            await cache.value(for: key) {
                loaderCount += 1
                loaderStarted = true
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    return self.found("Too late")
                } catch {
                    loaderObservedCancellation = Task.isCancelled
                    return .transientFailure
                }
            }
        }
        let started = await eventually { loaderStarted }
        XCTAssertTrue(started)

        let second = Task {
            await cache.value(for: key) {
                loaderCount += 1
                return self.found("Duplicate")
            }
        }
        await Task.yield()
        second.cancel()
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(loaderCount, 1)
        XCTAssertFalse(loaderObservedCancellation)

        first.cancel()
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertEqual(firstResult, .transientFailure)
        XCTAssertEqual(secondResult, .transientFailure)
        XCTAssertTrue(loaderObservedCancellation)
    }

    func testFoundLyricsAreSharedAcrossLocalizedMetadataForStableSourceID() async {
        let cache = LyricsCache()
        let localizedKey = LyricsCacheKey(
            provider: .lrclib,
            track: makeTrack(
                name: "현지화된 제목",
                sourceTrackID: "StableTrack123",
                artist: "현지화된 가수"
            )
        )
        let canonicalKey = LyricsCacheKey(
            provider: .lrclib,
            track: makeTrack(
                name: "Canonical Title",
                sourceTrackID: "StableTrack123",
                artist: "Canonical Artist"
            )
        )
        var loads = 0

        let first = await cache.value(for: localizedKey) {
            loads += 1
            return self.found("Shared")
        }
        let second = await cache.value(for: canonicalKey) {
            loads += 1
            return self.found("Wrong")
        }

        XCTAssertEqual(first, found("Shared"))
        XCTAssertEqual(second, found("Shared"))
        XCTAssertEqual(loads, 1)
    }

    func testNegativeLyricsRemainScopedToLocalizedQueryEvenWithStableSourceID() async {
        let cache = LyricsCache()
        let localizedKey = LyricsCacheKey(
            provider: .lrclib,
            track: makeTrack(
                name: "현지화된 제목",
                sourceTrackID: "StableTrack123",
                artist: "현지화된 가수"
            )
        )
        let canonicalKey = LyricsCacheKey(
            provider: .lrclib,
            track: makeTrack(
                name: "Canonical Title",
                sourceTrackID: "StableTrack123",
                artist: "Canonical Artist"
            )
        )
        var loads = 0

        _ = await cache.value(for: localizedKey) {
            loads += 1
            return .notFound
        }
        let canonical = await cache.value(for: canonicalKey) {
            loads += 1
            return self.found("Canonical")
        }

        XCTAssertEqual(canonical, found("Canonical"))
        XCTAssertEqual(loads, 2)
    }

    func testOlderLocalizedResultCannotOverwriteNewerStableIDResult() async {
        let cache = LyricsCache()
        let localizedKey = LyricsCacheKey(
            provider: .lrclib,
            track: makeTrack(name: "Localized", sourceTrackID: "StableTrack123")
        )
        let canonicalKey = LyricsCacheKey(
            provider: .lrclib,
            track: makeTrack(name: "Canonical", sourceTrackID: "StableTrack123")
        )
        var localizedContinuation: CheckedContinuation<LyricsFetchResult, Never>?
        var canonicalContinuation: CheckedContinuation<LyricsFetchResult, Never>?

        let localizedTask = Task {
            await cache.value(for: localizedKey) {
                await withCheckedContinuation { localizedContinuation = $0 }
            }
        }
        let localizedStarted = await eventually { localizedContinuation != nil }
        XCTAssertTrue(localizedStarted)

        let canonicalTask = Task {
            await cache.value(for: canonicalKey) {
                await withCheckedContinuation { canonicalContinuation = $0 }
            }
        }
        let canonicalStarted = await eventually { canonicalContinuation != nil }
        XCTAssertTrue(canonicalStarted)

        canonicalContinuation?.resume(returning: found("Canonical"))
        let canonicalResult = await canonicalTask.value
        XCTAssertEqual(canonicalResult, found("Canonical"))
        localizedContinuation?.resume(returning: found("Localized"))
        let localizedResult = await localizedTask.value
        XCTAssertEqual(localizedResult, found("Localized"))

        let cached = await cache.value(for: canonicalKey) { self.found("Wrong") }
        XCTAssertEqual(cached, found("Canonical"))
    }

    func testOlderFoundResultIsCachedWhenNewerStableIDLookupFails() async {
        let cache = LyricsCache()
        let olderKey = LyricsCacheKey(
            provider: .lrclib,
            track: makeTrack(name: "Localized", sourceTrackID: "StableTrack123")
        )
        let newerKey = LyricsCacheKey(
            provider: .lrclib,
            track: makeTrack(name: "Canonical", sourceTrackID: "StableTrack123")
        )
        var olderContinuation: CheckedContinuation<LyricsFetchResult, Never>?
        var newerContinuation: CheckedContinuation<LyricsFetchResult, Never>?

        let olderTask = Task {
            await cache.value(for: olderKey) {
                await withCheckedContinuation { olderContinuation = $0 }
            }
        }
        let olderStarted = await eventually { olderContinuation != nil }
        XCTAssertTrue(olderStarted)
        let newerTask = Task {
            await cache.value(for: newerKey) {
                await withCheckedContinuation { newerContinuation = $0 }
            }
        }
        let newerStarted = await eventually { newerContinuation != nil }
        XCTAssertTrue(newerStarted)

        newerContinuation?.resume(returning: .transientFailure)
        let newerResult = await newerTask.value
        XCTAssertEqual(newerResult, .transientFailure)
        olderContinuation?.resume(returning: found("Recovered older"))
        let olderResult = await olderTask.value
        XCTAssertEqual(olderResult, found("Recovered older"))

        var loads = 0
        let cached = await cache.value(for: newerKey) {
            loads += 1
            return self.found("Wrong")
        }
        XCTAssertEqual(cached, found("Recovered older"))
        XCTAssertEqual(loads, 0)
    }

    func testInvalidateClearsPositiveAndNegativeEntriesForAllProviders() async {
        let cache = LyricsCache()
        let track = makeTrack(name: "Localized", sourceTrackID: "StableTrack123")
        let clientKey = LyricsCacheKey(provider: .spotifyClient, track: track)
        let lrclibKey = LyricsCacheKey(provider: .lrclib, track: track)
        var loads = 0

        _ = await cache.value(for: clientKey) { loads += 1; return .notFound }
        _ = await cache.value(for: lrclibKey) { loads += 1; return self.found("Cached") }
        _ = await cache.value(for: clientKey) { loads += 1; return self.found("Should not load") }
        _ = await cache.value(for: lrclibKey) { loads += 1; return self.found("Should not load") }
        XCTAssertEqual(loads, 2)

        cache.invalidate(for: makeTrack(name: "Canonical", sourceTrackID: "StableTrack123"))

        let clientReloaded = await cache.value(for: clientKey) { loads += 1; return self.found("Fresh client") }
        let lrclibReloaded = await cache.value(for: lrclibKey) { loads += 1; return self.found("Fresh LRCLIB") }
        XCTAssertEqual(clientReloaded, found("Fresh client"))
        XCTAssertEqual(lrclibReloaded, found("Fresh LRCLIB"))
        XCTAssertEqual(loads, 4)
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<1_000 {
            if condition() { return true }
            await Task.yield()
        }
        return false
    }

    private func found(_ text: String) -> LyricsFetchResult {
        .found(Lyrics(lines: [LyricsLine(timeMs: 1_000, text: text)]))
    }

    private func makeTrack(
        name: String,
        sourceTrackID: String? = nil,
        artist: String = "Artist",
        album: String = "Album"
    ) -> MusicTrack {
        MusicTrack(
            source: .spotify,
            sourceTrackID: sourceTrackID,
            name: name,
            artist: artist,
            album: album,
            durationMs: 180_000,
            progressMs: 0,
            isPlaying: true
        )
    }
}

@MainActor
final class SharedRequestTests: XCTestCase {
    func testConcurrentCallersShareWorkAndOneCancellationKeepsItAlive() async {
        let request = SharedRequest<String>()
        var continuation: CheckedContinuation<String?, Never>?
        var loads = 0
        var loaderWasCancelled = false
        let first = Task {
            await request.value {
                loads += 1
                let result = await withCheckedContinuation { continuation = $0 }
                loaderWasCancelled = Task.isCancelled
                return result
            }
        }
        _ = await eventually { continuation != nil }
        var secondStarted = false
        let second = Task {
            secondStarted = true
            return await request.value { loads += 1; return "Duplicate" }
        }
        _ = await eventually { secondStarted }
        first.cancel()
        for _ in 0..<10 { await Task.yield() }
        continuation?.resume(returning: "Shared")
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertNil(firstResult)
        XCTAssertEqual(secondResult, "Shared")
        XCTAssertEqual(loads, 1)
        XCTAssertFalse(loaderWasCancelled)
        XCTAssertFalse(request.isRunning)
    }

    func testCancelledOldCompletionCannotClearReplacementRequest() async {
        let request = SharedRequest<String>()
        var oldContinuation: CheckedContinuation<String?, Never>?
        var newContinuation: CheckedContinuation<String?, Never>?
        var oldLoaderWasCancelled = false
        let old = Task {
            await request.value {
                let value = await withCheckedContinuation { oldContinuation = $0 }
                oldLoaderWasCancelled = Task.isCancelled
                return value
            }
        }
        _ = await eventually { oldContinuation != nil }
        old.cancel()
        let cancelled = await eventually { !request.isRunning }
        XCTAssertTrue(cancelled)
        let replacement = Task {
            await request.value { await withCheckedContinuation { newContinuation = $0 } }
        }
        _ = await eventually { newContinuation != nil }
        oldContinuation?.resume(returning: "Stale")
        let oldResult = await old.value
        XCTAssertNil(oldResult)
        XCTAssertTrue(oldLoaderWasCancelled)
        XCTAssertTrue(request.isRunning)
        newContinuation?.resume(returning: "Fresh")
        let replacementResult = await replacement.value
        XCTAssertEqual(replacementResult, "Fresh")
        XCTAssertFalse(request.isRunning)
    }

    func testFailedWorkCanBeRetried() async {
        let request = SharedRequest<String>()
        let failure = await request.value { nil }
        let success = await request.value { "Recovered" }
        XCTAssertNil(failure)
        XCTAssertEqual(success, "Recovered")
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<1000 {
            if condition() { return true }
            await Task.yield()
        }
        return false
    }
}

@MainActor
final class AuxiliaryRequestTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ControlledURLProtocol.state.reset()
    }

    func testConcurrentMetadataLookupsShareRequestAndKeepEachPlaybackSnapshot() async throws {
        let resolver = SpotifyMetadataResolver(urlSession: session())
        let firstTrack = track(progressMs: 1000, isPlaying: true)
        let secondTrack = track(progressMs: 9000, isPlaying: false)
        let first = Task { await resolver.resolve(firstTrack) }
        let second = Task { await resolver.resolve(secondTrack) }
        try await waitForRequests(1)
        ControlledURLProtocol.state.completeFirst(data: Self.metadata)
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertEqual(firstResult?.name, "Canonical")
        XCTAssertEqual(secondResult?.name, "Canonical")
        XCTAssertEqual(firstResult?.progressMs, 1000)
        XCTAssertEqual(secondResult?.progressMs, 9000)
        XCTAssertEqual(secondResult?.isPlaying, false)
        XCTAssertEqual(ControlledURLProtocol.state.requestCount, 1)
        let cached = await resolver.resolve(firstTrack)
        XCTAssertEqual(cached, firstResult)
        XCTAssertEqual(ControlledURLProtocol.state.requestCount, 1)
    }

    func testConcurrentLyricsRequestsShareTokenRefresh() async throws {
        let client = musixmatch()
        let first = Task { await client.fetch(for: track()) }
        let second = Task { await client.fetch(for: track()) }
        try await waitForRequests(1)
        ControlledURLProtocol.state.completeFirst(data: Self.token)
        try await waitForRequests(3)
        ControlledURLProtocol.state.completeFirst(data: Self.missingLyrics)
        ControlledURLProtocol.state.completeFirst(data: Self.missingLyrics)
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertEqual(firstResult, .notFound)
        XCTAssertEqual(secondResult, .notFound)
        XCTAssertEqual(ControlledURLProtocol.state.requestCount, 3)
    }

    func testCancellingOneTokenCallerKeepsOtherLyricsRequestAlive() async throws {
        let client = musixmatch()
        let first = Task { await client.fetch(for: track()) }
        let second = Task { await client.fetch(for: track()) }
        try await waitForRequests(1)
        first.cancel()
        ControlledURLProtocol.state.completeFirst(data: Self.token)
        try await waitForRequests(2)
        ControlledURLProtocol.state.completeFirst(data: Self.missingLyrics)
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertEqual(firstResult, .transientFailure)
        XCTAssertEqual(secondResult, .notFound)
        XCTAssertEqual(ControlledURLProtocol.state.requestCount, 2)
    }

    func testCancellingLastMetadataCallerCancelsTransportAndAllowsRetry() async throws {
        let resolver = SpotifyMetadataResolver(urlSession: session())
        let first = Task { await resolver.resolve(track()) }
        try await waitForRequests(1)
        first.cancel()
        let cancelled = await first.value
        XCTAssertNil(cancelled)
        XCTAssertEqual(ControlledURLProtocol.state.pendingCount, 0)
        let retry = Task { await resolver.resolve(track()) }
        try await waitForRequests(2)
        ControlledURLProtocol.state.completeFirst(data: Self.metadata)
        let result = await retry.value
        XCTAssertEqual(result?.name, "Canonical")
    }

    func testLateTokenRejectionDoesNotInvalidateAlreadyRefreshedToken() async throws {
        let defaults = makeDefaults()
        let preferences = AppPreferences(defaults: defaults)
        preferences.storeMusixmatchToken("old-token", expiresAt: Date().addingTimeInterval(600))
        let client = musixmatch(preferences: preferences)
        let first = Task { await client.fetch(for: track()) }
        let second = Task { await client.fetch(for: track()) }
        try await waitForRequests(2)
        ControlledURLProtocol.state.completeFirst(status: 401, data: Data())
        try await waitForRequests(3)
        ControlledURLProtocol.state.completeFirst(path: "token.get", data: Self.token)
        try await waitForRequests(4)
        ControlledURLProtocol.state.completeFirst(status: 401, data: Data())
        try await waitForRequests(5)
        ControlledURLProtocol.state.completeFirst(data: Self.missingLyrics)
        ControlledURLProtocol.state.completeFirst(data: Self.missingLyrics)
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertEqual(firstResult, .notFound)
        XCTAssertEqual(secondResult, .notFound)
        XCTAssertEqual(preferences.musixmatchToken, "shared-token")
        XCTAssertEqual(ControlledURLProtocol.state.requestCount, 5)
    }

    private func waitForRequests(_ count: Int) async throws {
        // Give both callers time to register before completing the controlled transport.
        for _ in 0..<100 {
            if ControlledURLProtocol.state.requestCount >= count {
                try await Task.sleep(for: .milliseconds(10))
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for \(count) requests")
        throw URLError(.timedOut)
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ControlledURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "AuxiliaryRequestTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func musixmatch(preferences: AppPreferences? = nil) -> MusixmatchClient {
        let preferences = preferences ?? AppPreferences(defaults: makeDefaults())
        return MusixmatchClient(preferences: preferences, urlSession: session(), decoder: LyricsPayloadDecoder())
    }

    private func track(progressMs: Int = 0, isPlaying: Bool = true) -> MusicTrack {
        MusicTrack(source: .spotify, sourceTrackID: "StableTrack123", name: "Track", artist: "Artist",
                   album: "Album", durationMs: 180000, progressMs: progressMs, isPlaying: isPlaying)
    }

    nonisolated private static let metadata = Data(#"<script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"state":{"data":{"entity":{"type":"track","id":"StableTrack123","name":"Canonical","artists":[{"name":"Artist"}],"duration":180000}}}}}}</script>"#.utf8)
    nonisolated private static let token = Data(#"{"message":{"header":{"status_code":200},"body":{"user_token":"shared-token"}}}"#.utf8)
    nonisolated private static let missingLyrics = Data(#"{"message":{"header":{"status_code":404},"body":[]}}"#.utf8)
}

@MainActor
final class LyricsServiceTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockURLProtocol.state.reset()
    }

    func testEarlierTransientFailureSurvivesLaterProviderMiss() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceSpotifyClient)
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        AppPreferences(defaults: defaults).storeMusixmatchToken("fixture", expiresAt: Date().addingTimeInterval(600))
        let client = SequencedSpotifyClient([.transientFailure, .notFound])
        let service = makeService(defaults: defaults, spotifyClient: client)
        MockURLProtocol.state.setHandler { _ in (404, Data()) }

        let failure = await service.getLyrics(for: makeTrack())
        let miss = await service.getLyrics(for: makeTrack())
        XCTAssertEqual(failure, .transientFailure)
        XCTAssertEqual(miss, .notFound)
        XCTAssertEqual(MockURLProtocol.state.requestCount, 1)
    }

    func testEnabledProvidersUseCoreOrderAndExcludeIneligibleTracks() {
        let defaults = makeDefaults()
        let preferences = AppPreferences(defaults: defaults)
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceSpotifyClient)
        XCTAssertEqual(preferences.lyricsProviders(for: makeTrack()), [.spotifyClient, .lrclib, .musixmatch])
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        XCTAssertEqual(preferences.lyricsProviders(for: makeTrack()), [.spotifyClient, .musixmatch])
        let local = MusicTrack(source: .spotify, itemKind: .localTrack, name: "A", artist: "B", album: "",
                               durationMs: 1000, progressMs: 0, isPlaying: true)
        let episode = MusicTrack(source: .spotify, itemKind: .episode, name: "A", artist: "B", album: "",
                                 durationMs: 1000, progressMs: 0, isPlaying: true)
        XCTAssertEqual(preferences.lyricsProviders(for: local), [.musixmatch])
        XCTAssertEqual(preferences.lyricsProviders(for: episode), [])
    }

    func testSpotifyMissFallsBackToLRCLIBWithoutRequestingMusixmatch() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceSpotifyClient)
        let client = SequencedSpotifyClient([.notFound])
        let service = makeService(defaults: defaults, spotifyClient: client)
        MockURLProtocol.state.setHandler { request in
            XCTAssertEqual(request.url?.host, "lrclib.net")
            return (200, Data(Self.lrclibExactResponse.utf8))
        }
        let result = await service.getLyrics(for: makeTrack())
        XCTAssertEqual(result.source, "LRCLIB")
        XCTAssertEqual(result.lyrics?.lines.first?.text, "Hello")
        let clientRequests = await client.requestCount
        XCTAssertEqual(clientRequests, 1)
        XCTAssertEqual(MockURLProtocol.state.requestCount, 1)
    }

    func testSpotifyAndLRCLIBMissesFallBackToMusixmatchInOrder() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceSpotifyClient)
        AppPreferences(defaults: defaults).storeMusixmatchToken("cached-token", expiresAt: Date().addingTimeInterval(600))
        let client = SequencedSpotifyClient([.notFound])
        let service = makeService(defaults: defaults, spotifyClient: client)
        MockURLProtocol.state.setHandler { request in
            if request.url?.host == "lrclib.net" { return (404, Data()) }
            return (200, Data(Self.musixmatchResponse.utf8))
        }
        let result = await service.getLyrics(for: makeTrack())
        XCTAssertEqual(result.source, "Musixmatch")
        let clientRequests = await client.requestCount
        XCTAssertEqual(clientRequests, 1)
        XCTAssertEqual(MockURLProtocol.state.requestHosts, [
            "lrclib.net", "lrclib.net", "lrclib.net", "apic-desktop.musixmatch.com",
        ])
    }

    func testReconnectedSpotifyTakesPriorityOverCachedFallbackLyrics() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceSpotifyClient)
        let clientLyrics = Lyrics(lines: [LyricsLine(timeMs: 1_000, text: "From client")])
        let client = SequencedSpotifyClient([.transientFailure, .found(clientLyrics)])
        let service = makeService(defaults: defaults, spotifyClient: client)
        MockURLProtocol.state.setHandler { _ in (200, Data(Self.lrclibExactResponse.utf8)) }

        let offline = await service.getLyrics(for: makeTrack())
        let connected = await service.getLyrics(for: makeTrack())
        XCTAssertEqual(offline.source, "LRCLIB")
        XCTAssertEqual(connected.source, "Spotify 클라이언트")
        XCTAssertEqual(connected.lyrics, clientLyrics)
        XCTAssertEqual(MockURLProtocol.state.requestCount, 1)
        let clientRequests = await client.requestCount
        XCTAssertEqual(clientRequests, 2)
    }

    func testFallbackDecoderPreservesGapsWithoutAcceptingEmptyLyrics() async {
        let decoder = LyricsPayloadDecoder()
        let withGap = Data(#"{"syncedLyrics":"[00:01.00]Voice\n[00:02.00]\n[00:03.00]Next"}"#.utf8)
        let result = await decoder.decodeLRCLIB(withGap)
        XCTAssertEqual(result.lyrics?.lookup(at: 2_500).currentText, "")
        let blanksOnly = Data(#"{"syncedLyrics":"[00:01.00]\n[00:02.00]"}"#.utf8)
        let empty = await decoder.decodeLRCLIB(blanksOnly)
        XCTAssertEqual(empty, .notFound)
    }

    func testLRCLIBExactRequestUsesFullSignatureAndSessionCache() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let service = makeService(defaults: defaults)

        MockURLProtocol.state.setHandler { request in
            XCTAssertEqual(request.url?.path, "/api/get")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems ?? []
            let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(query["track_name"], "Track")
            XCTAssertEqual(query["artist_name"], "Artist")
            XCTAssertEqual(query["album_name"], "Album")
            XCTAssertEqual(query["duration"], "180")
            XCTAssertTrue(
                request.value(forHTTPHeaderField: "User-Agent")?
                    .hasPrefix("SurfLyrics/") == true
            )
            return (200, Data(Self.lrclibExactResponse.utf8))
        }

        let first = await service.getLyrics(for: makeTrack())
        let second = await service.getLyrics(for: makeTrack())

        XCTAssertEqual(first.lyrics?.lines.first?.text, "Hello")
        XCTAssertEqual(first.source, "LRCLIB")
        XCTAssertEqual(second.lyrics, first.lyrics)
        XCTAssertEqual(MockURLProtocol.state.requestCount, 1)
    }

    func testLRCLIBExactLookupStripsAppleMusicReleaseSuffixOnly() {
        func album(_ source: MusicPlayer, _ name: String) -> String {
            LRCLIBClient.exactLookupAlbum(for: MusicTrack(
                source: source, name: "Track", artist: "Artist", album: name,
                durationMs: 180_000, progressMs: 0, isPlaying: true
            ))
        }
        XCTAssertEqual(album(.appleMusic, "Very Nice - Single"), "Very Nice")
        XCTAssertEqual(album(.appleMusic, "Debut - EP"), "Debut")
        XCTAssertEqual(album(.appleMusic, "Plain Album"), "Plain Album")
        XCTAssertEqual(album(.appleMusic, " - Single"), "- Single")
        XCTAssertEqual(album(.spotify, "Very Nice - Single"), "Very Nice - Single")
    }

    func testLRCLIBSearchSelectsCanonicalCandidateAfterExactMiss() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let service = makeService(defaults: defaults)
        let track = makeTrack(
            name: "HÉLLO！ (feat. Guest)",
            artist: "Beyoncé feat. JAY-Z"
        )

        MockURLProtocol.state.setHandler { request in
            if request.url?.path == "/api/get" {
                return (404, Data())
            }
            XCTAssertEqual(request.url?.path, "/api/search")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems ?? []
            let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(query["track_name"], "HÉLLO！ (feat. Guest)")
            XCTAssertEqual(query["artist_name"], "Beyoncé feat. JAY-Z")
            return (200, Data(Self.lrclibCanonicalSearchResponse.utf8))
        }

        let result = await service.getLyrics(for: track)

        XCTAssertEqual(result.lyrics?.lines.first?.text, "Canonical")
        XCTAssertEqual(result.source, "LRCLIB")
        XCTAssertEqual(MockURLProtocol.state.requestCount, 2)
    }

    func testLRCLIBTitleOnlySearchRecoversAfterArtistConstrainedSearchMisses() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let service = makeService(defaults: defaults)
        let track = makeTrack(name: "Dynamite", artist: "BTS", album: "BE")

        MockURLProtocol.state.setHandler { request in
            if request.url?.path == "/api/get" {
                return (404, Data())
            }
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems ?? []
            let hasArtist = items.contains(where: { $0.name == "artist_name" })
            if hasArtist {
                return (200, Data("[]".utf8))
            }
            return (200, Data(Self.lrclibLocalizedArtistSearchResponse.utf8))
        }

        let result = await service.getLyrics(for: track)

        XCTAssertEqual(result.lyrics?.lines.first?.text, "Recovered")
        XCTAssertEqual(result.source, "LRCLIB")
        XCTAssertEqual(MockURLProtocol.state.requestCount, 3)
    }

    func testSpotifyEmbedMetadataRecoversFullyLocalizedTitleAndArtist() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let service = makeService(defaults: defaults)
        let track = makeTrack(
            sourceTrackID: "StableTrack123",
            name: "현지화된 제목",
            artist: "현지화된 가수",
            album: "Localized Album",
            durationMs: 179_000
        )

        MockURLProtocol.state.setHandler { request in
            if request.url?.host == "open.spotify.com" {
                XCTAssertEqual(request.url?.path, "/embed/track/StableTrack123")
                return (200, Data(Self.spotifyEmbedResponse.utf8))
            }

            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems ?? []
            let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
            if query["track_name"] == "Canonical Title",
                query["artist_name"] == "Canonical Artist",
                request.url?.path == "/api/get"
            {
                XCTAssertEqual(query["duration"], "180")
                return (200, Data(Self.lrclibCanonicalExactResponse.utf8))
            }
            return request.url?.path == "/api/get"
                ? (404, Data())
                : (200, Data("[]".utf8))
        }

        let result = await service.getLyrics(for: track)

        XCTAssertEqual(result.lyrics?.lines.first?.text, "Canonical fallback")
        XCTAssertEqual(result.source, "LRCLIB")
        XCTAssertEqual(MockURLProtocol.state.requestCount, 5)
    }

    func testSpotifyEmbedResolverRejectsMismatchedTrackID() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let resolver = SpotifyMetadataResolver(
            urlSession: URLSession(configuration: configuration)
        )
        let track = makeTrack(sourceTrackID: "ExpectedTrack123")
        MockURLProtocol.state.setHandler { _ in
            (200, Data(Self.spotifyEmbedResponse.utf8))
        }

        let resolved = await resolver.resolve(track)

        XCTAssertNil(resolved)
    }

    func testSpotifyEmbedResolverCachesMetadataByStableID() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let resolver = SpotifyMetadataResolver(
            urlSession: URLSession(configuration: configuration)
        )
        let track = makeTrack(sourceTrackID: "StableTrack123")
        MockURLProtocol.state.setHandler { _ in
            (200, Data(Self.spotifyEmbedResponse.utf8))
        }

        let first = await resolver.resolve(track)
        let second = await resolver.resolve(track)

        XCTAssertEqual(first?.name, "Canonical Title")
        XCTAssertEqual(second?.artist, "Canonical Artist")
        XCTAssertEqual(MockURLProtocol.state.requestCount, 1)
    }

    func testSpotifyEmbedResolverEvictsLeastRecentlyUsedMetadata() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let resolver = SpotifyMetadataResolver(
            urlSession: URLSession(configuration: configuration),
            cacheCapacity: 2
        )
        MockURLProtocol.state.setHandler { request in
            let trackID = request.url!.lastPathComponent
            let response = Self.spotifyEmbedResponse.replacingOccurrences(
                of: "StableTrack123", with: trackID
            )
            return (200, Data(response.utf8))
        }

        _ = await resolver.resolve(makeTrack(sourceTrackID: "FirstTrack123"))
        _ = await resolver.resolve(makeTrack(sourceTrackID: "SecondTrack123"))
        _ = await resolver.resolve(makeTrack(sourceTrackID: "FirstTrack123"))
        _ = await resolver.resolve(makeTrack(sourceTrackID: "ThirdTrack123"))
        _ = await resolver.resolve(makeTrack(sourceTrackID: "SecondTrack123"))

        XCTAssertEqual(MockURLProtocol.state.requestCount, 4)
    }

    func testMusixmatchRunsAfterAllLRCLIBLookupsMiss() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        AppPreferences(defaults: defaults).storeMusixmatchToken(
            "cached-token",
            expiresAt: Date().addingTimeInterval(600)
        )
        let service = makeService(defaults: defaults)

        MockURLProtocol.state.setHandler { request in
            if request.url?.host == "lrclib.net" {
                return (404, Data())
            }
            return (200, Data(Self.musixmatchResponse.utf8))
        }

        let result = await service.getLyrics(for: makeTrack())

        XCTAssertEqual(result.lyrics?.lines.first?.text, "Hello")
        XCTAssertEqual(result.source, "Musixmatch")
        XCTAssertEqual(MockURLProtocol.state.requestCount, 4)
    }

    func testMusixmatchUsesValidCachedTokenAndCachesLyrics() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let preferences = AppPreferences(defaults: defaults)
        preferences.storeMusixmatchToken("cached-token", expiresAt: Date().addingTimeInterval(600))
        let service = makeService(defaults: defaults)

        MockURLProtocol.state.setHandler { request in
            XCTAssertTrue(request.url?.path.contains("macro.subtitles.get") == true)
            return (200, Data(Self.musixmatchResponse.utf8))
        }

        let first = await service.getLyrics(for: makeTrack())
        let second = await service.getLyrics(for: makeTrack())

        XCTAssertEqual(first.lyrics?.lines.first?.text, "Hello")
        XCTAssertEqual(first.source, "Musixmatch")
        XCTAssertEqual(second.lyrics, first.lyrics)
        XCTAssertEqual(MockURLProtocol.state.requestCount, 1)
    }

    func testMusixmatchUsesSharedMatcherForCanonicalMetadata() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        AppPreferences(defaults: defaults).storeMusixmatchToken(
            "cached-token",
            expiresAt: Date().addingTimeInterval(600)
        )
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { _ in
            (200, Data(Self.musixmatchCanonicalResponse.utf8))
        }

        let result = await service.getLyrics(for: makeTrack(
            name: "HÉLLO！ (feat. Guest)",
            artist: "Beyoncé feat. JAY-Z"
        ))

        XCTAssertEqual(result.lyrics?.lines.first?.text, "Canonical")
        XCTAssertEqual(result.source, "Musixmatch")
    }

    func testMusixmatchRejectsConflictingEdition() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        AppPreferences(defaults: defaults).storeMusixmatchToken(
            "cached-token",
            expiresAt: Date().addingTimeInterval(600)
        )
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { _ in
            (200, Data(Self.musixmatchLiveResponse.utf8))
        }

        let result = await service.getLyrics(for: makeTrack())

        XCTAssertNil(result.lyrics)
        XCTAssertNil(result.source)
    }

    func testMusixmatchRejectsSubtitleWithoutMatchedTrackMetadata() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        AppPreferences(defaults: defaults).storeMusixmatchToken(
            "cached-token",
            expiresAt: Date().addingTimeInterval(600)
        )
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { _ in
            (200, Data(Self.musixmatchSubtitleOnlyResponse.utf8))
        }

        let result = await service.getLyrics(for: makeTrack())

        XCTAssertNil(result.lyrics)
        XCTAssertNil(result.source)
    }

    func testNonFiniteProviderDurationDoesNotCrashDecoder() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { request in
            if request.url?.path == "/api/get" {
                return (404, Data())
            }
            return (200, Data(Self.lrclibNonFiniteDurationResponse.utf8))
        }

        let result = await service.getLyrics(for: makeTrack())

        XCTAssertEqual(result.lyrics?.lines.first?.text, "Safe")
        XCTAssertEqual(result.source, "LRCLIB")
    }

    func testOverflowProviderDurationDoesNotCrashDecoder() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { request in
            if request.url?.path == "/api/get" {
                return (404, Data())
            }
            return (200, Data(Self.lrclibOverflowDurationResponse.utf8))
        }

        let result = await service.getLyrics(for: makeTrack())

        XCTAssertEqual(result.lyrics?.lines.first?.text, "Safe")
        XCTAssertEqual(result.source, "LRCLIB")
    }

    func testExpiredMusixmatchTokenIsRefreshedBeforeLyricsRequest() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let preferences = AppPreferences(defaults: defaults)
        preferences.storeMusixmatchToken("expired-token", expiresAt: Date().addingTimeInterval(-1))
        let service = makeService(defaults: defaults)

        MockURLProtocol.state.setHandler { request in
            if request.url?.path.contains("token.get") == true {
                return (200, Data(#"{"message":{"body":{"user_token":"fresh-token"}}}"#.utf8))
            }
            let token = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "usertoken" })?.value
            XCTAssertEqual(token, "fresh-token")
            return (200, Data(Self.musixmatchResponse.utf8))
        }

        let result = await service.getLyrics(for: makeTrack())

        XCTAssertEqual(result.lyrics?.lines.first?.text, "Hello")
        XCTAssertEqual(preferences.musixmatchToken, "fresh-token")
        XCTAssertEqual(MockURLProtocol.state.requestCount, 2)
    }

    func testMalformedPayloadIsTransientAndNotCached() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { _ in (200, Data("not-json".utf8)) }

        _ = await service.getLyrics(for: makeTrack())
        _ = await service.getLyrics(for: makeTrack())

        XCTAssertEqual(MockURLProtocol.state.requestCount, 2)
    }

    func testLRCLIBRateLimitStartsClientCooldown() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceMusixmatch)
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { _ in (429, Data()) }

        let first = await service.getLyrics(for: makeTrack())
        let second = await service.getLyrics(for: makeTrack())

        XCTAssertEqual(first, .transientFailure)
        XCTAssertEqual(second, .transientFailure)
        XCTAssertEqual(MockURLProtocol.state.requestCount, 1)
    }

    func testMusixmatchSendsSpotifyIDAndAcceptsConfirmedLocalizedMetadata() async {
        let defaults = makeDefaults()
        let preferences = AppPreferences(defaults: defaults)
        preferences.storeMusixmatchToken("cached-token", expiresAt: Date().addingTimeInterval(600))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let client = MusixmatchClient(
            preferences: preferences,
            urlSession: URLSession(configuration: configuration),
            decoder: LyricsPayloadDecoder()
        )
        MockURLProtocol.state.setHandler { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(items?.first { $0.name == "track_spotify_id" }?.value, "StableTrack123")
            return (200, Data(Self.musixmatchSpotifyIDResponse.utf8))
        }
        let result = await client.fetch(for: makeTrack(
            sourceTrackID: "StableTrack123", name: "지역화된 제목", artist: "지역화된 가수"
        ))
        XCTAssertEqual(result, .found(Lyrics(lines: [LyricsLine(timeMs: 1_000, text: "Hello")])))
        XCTAssertEqual(MockURLProtocol.state.requestCount, 1)
    }

    func testMusixmatchRejectsDifferentSpotifyIDEvenWhenMetadataMatches() async {
        let result = await LyricsPayloadDecoder().decodeMusixmatch(
            Data(Self.musixmatchSpotifyIDResponse.utf8),
            expectedTrack: makeTrack(sourceTrackID: "DifferentTrack")
        )
        XCTAssertEqual(result, .notFound)
    }

    func testMusixmatchRejectsUnrelatedResponseForReportedSpotifyTrack() async {
        let response = Self.musixmatchResponse
            .replacingOccurrences(of: "\"Track\"", with: "\"NOKIA\"")
            .replacingOccurrences(of: "\"Artist\"", with: "\"Drake\"")
        let result = await LyricsPayloadDecoder().decodeMusixmatch(
            Data(response.utf8),
            expectedTrack: makeTrack(
                sourceTrackID: "6vgarqZvEEzWUgCK45gCfz",
                name: "Faded Words (My Royal Nemesis : Original Television Soundtrack)",
                artist: "An da eun", durationMs: 246_660
            )
        )
        XCTAssertEqual(result, .notFound)
    }

    func testMusixmatchRefreshesRejectedTokenInsideHTTP200AndRetries() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        let preferences = AppPreferences(defaults: defaults)
        preferences.storeMusixmatchToken("rejected-token", expiresAt: Date().addingTimeInterval(600))
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { request in
            if request.url?.lastPathComponent == "token.get" {
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
                return (200, Data(#"{"message":{"header":{"status_code":200},"body":{"user_token":"fresh-token"}}}"#.utf8))
            }
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            if items?.first(where: { $0.name == "usertoken" })?.value == "rejected-token" {
                return (200, Data(#"{"message":{"header":{"status_code":401,"hint":"renew"},"body":[]}}"#.utf8))
            }
            return (200, Data(Self.musixmatchResponse.utf8))
        }
        let result = await service.getLyrics(for: makeTrack())
        XCTAssertEqual(result.lyrics?.lines.first?.text, "Hello")
        XCTAssertEqual(preferences.musixmatchToken, "fresh-token")
        XCTAssertEqual(MockURLProtocol.state.requestCount, 3)
    }

    func testMusixmatchRefreshesNestedRejectedTokenInsideHTTP200() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        let preferences = AppPreferences(defaults: defaults)
        preferences.storeMusixmatchToken("rejected-token", expiresAt: Date().addingTimeInterval(600))
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { request in
            if request.url?.lastPathComponent == "token.get" {
                return (200, Data(#"{"message":{"body":{"user_token":"fresh-token"}}}"#.utf8))
            }
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            if items?.first(where: { $0.name == "usertoken" })?.value == "rejected-token" {
                return (200, Data(#"{"message":{"body":{"macro_calls":{"matcher.track.get":{"message":{"header":{"status_code":401},"body":[]}}}}}}"#.utf8))
            }
            return (200, Data(Self.musixmatchResponse.utf8))
        }

        let result = await service.getLyrics(for: makeTrack())

        XCTAssertEqual(result.lyrics?.lines.first?.text, "Hello")
        XCTAssertEqual(preferences.musixmatchToken, "fresh-token")
        XCTAssertEqual(MockURLProtocol.state.requestCount, 3)
    }

    func testMusixmatchRefreshIsBoundedWhenNewTokenIsAlsoRejected() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        let preferences = AppPreferences(defaults: defaults)
        preferences.storeMusixmatchToken("rejected-token", expiresAt: Date().addingTimeInterval(600))
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { request in
            if request.url?.lastPathComponent == "token.get" {
                return (200, Data(#"{"message":{"body":{"user_token":"also-rejected"}}}"#.utf8))
            }
            return (401, Data())
        }
        let result = await service.getLyrics(for: makeTrack())
        XCTAssertNil(result.lyrics)
        XCTAssertNil(preferences.musixmatchToken)
        XCTAssertEqual(MockURLProtocol.state.requestCount, 3)
    }

    func testMusixmatchNestedServiceFailureIsNotNegativeCached() async {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceLRCLIB)
        AppPreferences(defaults: defaults).storeMusixmatchToken(
            "cached-token", expiresAt: Date().addingTimeInterval(600)
        )
        let service = makeService(defaults: defaults)
        MockURLProtocol.state.setHandler { _ in
            (200, Data(#"{"message":{"header":{"status_code":200},"body":{"macro_calls":{"matcher.track.get":{"message":{"header":{"status_code":503},"body":[]}}}}}}"#.utf8))
        }
        let failed = await service.getLyrics(for: makeTrack())
        XCTAssertNil(failed.lyrics)
        MockURLProtocol.state.setHandler { _ in (200, Data(Self.musixmatchResponse.utf8)) }
        let recovered = await service.getLyrics(for: makeTrack())
        XCTAssertEqual(recovered.lyrics?.lines.first?.text, "Hello")
        XCTAssertEqual(MockURLProtocol.state.requestCount, 2)
    }

    func testMusixmatchStatusesAreDecodedBeforeEmptyArrayBodies() async {
        let decoder = LyricsPayloadDecoder()
        let cases: [(Int, LyricsFetchResult)] = [
            (401, .transientFailure), (403, .transientFailure),
            (404, .notFound), (429, .transientFailure), (500, .transientFailure),
        ]
        for (code, expected) in cases {
            let data = Data("{\"message\":{\"header\":{\"status_code\":\(code)},\"body\":[]}}".utf8)
            let result = await decoder.decodeMusixmatch(data, expectedTrack: makeTrack())
            XCTAssertEqual(result, expected)
        }
        let nested = Data(#"{"message":{"body":{"macro_calls":{"track.subtitles.get":{"message":{"header":{"status_code":401},"body":[]}}}}}}"#.utf8)
        let needsRefresh = await decoder.musixmatchRequiresTokenRefresh(nested)
        XCTAssertTrue(needsRefresh)
        let token = await decoder.decodeMusixmatchToken(
            Data(#"{"message":{"header":{"status_code":401},"body":{"user_token":"invalid"}}}"#.utf8)
        )
        XCTAssertNil(token)
    }

    nonisolated private static var musixmatchSpotifyIDResponse: String {
        musixmatchResponse.replacingOccurrences(
            of: "\"track_name\":\"Track\"",
            with: "\"track_spotify_id\":\"StableTrack123\",\"track_name\":\"Track\""
        )
    }

    private func makeService(
        defaults: UserDefaults, spotifyClient: (any SpotifyClientLyricsProviding)? = nil
    ) -> LyricsService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return LyricsService(
            preferences: AppPreferences(defaults: defaults),
            urlSession: URLSession(configuration: configuration),
            spotifyClient: spotifyClient
        )
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "LyricsServiceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppPreferenceKey.lyricsSourceSpotifyClient)
        return defaults
    }

    private func makeTrack(
        sourceTrackID: String? = nil,
        name: String = "Track",
        artist: String = "Artist",
        album: String = "Album",
        durationMs: Int = 180_000
    ) -> MusicTrack {
        MusicTrack(
            source: .spotify,
            sourceTrackID: sourceTrackID,
            name: name,
            artist: artist,
            album: album,
            durationMs: durationMs,
            progressMs: 0,
            isPlaying: true
        )
    }

    nonisolated private static let lrclibExactResponse = #"{"id":1,"trackName":"Track","artistName":"Artist","albumName":"Album","duration":180,"syncedLyrics":"[00:01.00]Hello"}"#
    nonisolated private static let lrclibCanonicalSearchResponse = #"[{"id":1,"trackName":"Hello","artistName":"Wrong Artist","albumName":"Other","duration":180,"syncedLyrics":"[00:01.00]Wrong"},{"id":2,"trackName":"hello","artistName":"Beyonce","albumName":"Album","duration":180.5,"syncedLyrics":"[00:01.00]Canonical"}]"#
    nonisolated private static let lrclibLocalizedArtistSearchResponse = #"[{"id":3,"trackName":"Dynamite","artistName":"BTS","albumName":"BE","duration":180,"syncedLyrics":"[00:01.00]Recovered"}]"#
    nonisolated private static let lrclibCanonicalExactResponse = #"{"id":6,"trackName":"Canonical Title","artistName":"Canonical Artist","albumName":"Localized Album","duration":180,"syncedLyrics":"[00:01.00]Canonical fallback"}"#
    nonisolated private static let spotifyEmbedResponse = #"<!doctype html><script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"state":{"data":{"entity":{"type":"track","id":"StableTrack123","name":"Canonical Title","artists":[{"name":"Canonical Artist"}],"duration":180123}}}}}}</script>"#
    nonisolated private static let lrclibNonFiniteDurationResponse = #"[{"id":4,"trackName":"Track","artistName":"Artist","albumName":"Album","duration":"NaN","syncedLyrics":"[00:01.00]Safe"}]"#
    nonisolated private static let lrclibOverflowDurationResponse = #"[{"id":5,"trackName":"Track","artistName":"Artist","albumName":"Album","duration":"9.223372036854776e15","syncedLyrics":"[00:01.00]Safe"}]"#
    nonisolated private static let musixmatchResponse = #"{"message":{"body":{"macro_calls":{"matcher.track.get":{"message":{"body":{"track":{"track_name":"Track","artist_name":"Artist","track_length":180}}}},"track.subtitles.get":{"message":{"body":{"subtitle_list":[{"subtitle":{"subtitle_body":"[00:01.00]Hello"}}]}}}}}}}"#
    nonisolated private static let musixmatchCanonicalResponse = #"{"message":{"body":{"macro_calls":{"matcher.track.get":{"message":{"body":{"track":{"track_name":"hello","artist_name":"beyonce","album_name":"Album","track_length":180}}}},"track.subtitles.get":{"message":{"body":{"subtitle_list":[{"subtitle":{"subtitle_body":"[00:01.00]Canonical"}}]}}}}}}}"#
    nonisolated private static let musixmatchLiveResponse = #"{"message":{"body":{"macro_calls":{"matcher.track.get":{"message":{"body":{"track":{"track_name":"Track (Live)","artist_name":"Artist","album_name":"Album","track_length":180}}}},"track.subtitles.get":{"message":{"body":{"subtitle_list":[{"subtitle":{"subtitle_body":"[00:01.00]Wrong edition"}}]}}}}}}}"#
    nonisolated private static let musixmatchSubtitleOnlyResponse = #"{"message":{"body":{"macro_calls":{"track.subtitles.get":{"message":{"body":{"subtitle_list":[{"subtitle":{"subtitle_body":"[00:01.00]Unverified"}}]}}}}}}}"#
}

private final class MockURLProtocol: URLProtocol {
    static let state = State()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (statusCode, data) = Self.state.response(for: request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    final class State: @unchecked Sendable {
        typealias Handler = @Sendable (URLRequest) -> (Int, Data)

        private let lock = NSLock()
        private var handler: Handler?
        private var count = 0
        private var hosts: [String] = []

        var requestHosts: [String] { lock.withLock { hosts } }

        var requestCount: Int {
            lock.withLock { count }
        }

        func setHandler(_ handler: @escaping Handler) {
            lock.withLock { self.handler = handler }
        }

        func response(for request: URLRequest) -> (Int, Data) {
            lock.withLock {
                count += 1
                hosts.append(request.url?.host ?? "")
                return handler?(request) ?? (500, Data())
            }
        }

        func reset() {
            lock.withLock {
                handler = nil
                count = 0
                hosts = []
            }
        }
    }
}

private actor SequencedSpotifyClient: SpotifyClientLyricsProviding {
    private var results: [LyricsFetchResult]
    private(set) var requestCount = 0

    init(_ results: [LyricsFetchResult]) { self.results = results }

    func fetch(for track: MusicTrack) async -> LyricsFetchResult {
        requestCount += 1
        return results.isEmpty ? .notFound : results.removeFirst()
    }
}

private final class ControlledURLProtocol: URLProtocol {
    static let state = State()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.state.add(self) }
    override func stopLoading() { Self.state.remove(self) }

    private func complete(status: Int, data: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [ControlledURLProtocol] = []
        private var count = 0

        var requestCount: Int { lock.withLock { count } }
        var pendingCount: Int { lock.withLock { pending.count } }

        func add(_ request: ControlledURLProtocol) {
            lock.withLock { pending.append(request); count += 1 }
        }

        func remove(_ request: ControlledURLProtocol) {
            lock.withLock { pending.removeAll { $0 === request } }
        }

        func completeFirst(path: String? = nil, status: Int = 200, data: Data) {
            let request: ControlledURLProtocol? = lock.withLock {
                guard let index = pending.firstIndex(where: { path == nil || $0.request.url?.lastPathComponent == path })
                else { return nil }
                return pending.remove(at: index)
            }
            guard let request else { return XCTFail("No matching pending request") }
            request.complete(status: status, data: data)
        }

        func reset() { lock.withLock { pending = []; count = 0 } }
    }
}
