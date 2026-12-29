import Foundation

struct LyricsCacheKey: Hashable, Sendable {
    let provider: LyricsProvider
    fileprivate let identity: TrackIdentity
    private let player, sourceID, title, artist, album: String
    private let durationMs: Int

    init(provider: LyricsProvider, track: MusicTrack) {
        self.provider = provider
        let name = Self.cleaned(track.name)
        artist = Self.cleaned(track.artist)
        album = Self.cleaned(track.album)
        let id = track.sourceTrackID.map(Self.cleaned).flatMap { $0.isEmpty ? nil : $0 }
        if let id {
            identity = .sourceTrackID(source: track.source, id: id)
        } else {
            identity = .metadata(
                source: track.source, itemKind: track.itemKind, name: name, artist: artist,
                album: album, durationMs: track.durationMs
            )
        }
        // The item kind scopes metadata queries, but successful source IDs
        // still match across localizations. These fields never leave the cache.
        player = track.source.rawValue
        sourceID = id ?? ""
        title = (track.itemKind == .track ? "0:" : "\(track.itemKind):") + name
        durationMs = track.durationMs
    }

    private static func cleaned(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }

    // The C view borrows each UTF-8 buffer for the synchronous call only.
    fileprivate func withTrack<R>(_ body: (SLCacheTrack) -> R) -> R {
        Self.withField(player) { source in
            Self.withField(sourceID) { id in
                Self.withField(title) { name in
                    Self.withField(artist) { artist in
                        Self.withField(album) { album in
                            body(SLCacheTrack(
                                player: source, source_id: id, title: name, artist: artist,
                                album: album, duration_ms: Int64(durationMs)
                            ))
                        }
                    }
                }
            }
        }
    }

    private static func withField<R>(_ text: String, _ body: (SLCacheText) -> R) -> R {
        var text = text
        return text.withUTF8 { body(SLCacheText(ptr: $0.baseAddress, len: $0.count)) }
    }
}

// Rust owns one retain for the lifetime of each positive cache entry. The
// immutable box shares Swift's copy-on-write array with the active playback.
private final class CachedLyrics: Sendable {
    let value: Lyrics
    init(_ value: Lyrics) { self.value = value }
}

private func releaseCachedLyrics(_ pointer: UnsafeMutableRawPointer?) {
    if let pointer { Unmanaged<CachedLyrics>.fromOpaque(pointer).release() }
}

@MainActor
final class LyricsCache {
    private final class InFlightRequest {
        let task: Task<LyricsFetchResult, Never>
        let generation: UInt64
        var waiters: Set<UInt64> = []

        init(task: Task<LyricsFetchResult, Never>, generation: UInt64) {
            self.task = task
            self.generation = generation
        }
    }

    private let store: OpaquePointer
    private let now: () -> Date
    private var inFlight: [LyricsCacheKey: InFlightRequest] = [:]
    private var generation: UInt64 = 0

    init(
        capacity: Int = 64,
        negativeTTL: TimeInterval = 300,
        now: @escaping () -> Date = Date.init
    ) {
        store = sl_cache_new(max(1, capacity), Self.milliseconds(negativeTTL))!
        self.now = now
    }

    isolated deinit { sl_cache_free(store) }

    func value(
        for key: LyricsCacheKey,
        loader: @escaping @MainActor () async -> LyricsFetchResult
    ) async -> LyricsFetchResult {
        guard !Task.isCancelled else { return .transientFailure }
        if let result = cached(for: key) { return result }

        generation &+= 1
        let waiter = generation
        let request: InFlightRequest
        if let shared = inFlight[key] {
            request = shared
        } else {
            request = InFlightRequest(
                task: Task { Task.isCancelled ? .transientFailure : await loader() },
                generation: generation
            )
            inFlight[key] = request
        }

        request.waiters.insert(waiter)
        let result = await withTaskCancellationHandler {
            await request.task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiting(for: key, waiter: waiter) }
        }
        if Task.isCancelled {
            cancelWaiting(for: key, waiter: waiter)
            return .transientFailure
        }
        guard !request.task.isCancelled else { return .transientFailure }
        if inFlight[key] === request {
            inFlight[key] = nil
            remember(result, for: key, generation: request.generation)
        }
        return result
    }

    func invalidate(for track: MusicTrack) {
        let key = LyricsCacheKey(provider: .spotifyClient, track: track)
        // Detach before cancelling. An uncooperative late reply must never
        // become the result of the next manual reload or overwrite its entry.
        for (candidate, request) in inFlight where candidate.identity == key.identity {
            inFlight[candidate] = nil
            request.task.cancel()
        }
        key.withTrack { sl_cache_invalidate(store, $0) }
    }

    private func cancelWaiting(for key: LyricsCacheKey, waiter: UInt64) {
        guard let request = inFlight[key], request.waiters.remove(waiter) != nil else { return }
        if request.waiters.isEmpty {
            inFlight[key] = nil
            request.task.cancel()
        }
    }

    private func cached(for key: LyricsCacheKey) -> LyricsFetchResult? {
        let timestamp = Self.milliseconds(now().timeIntervalSince1970)
        return key.withTrack { track in
            let hit = sl_cache_get(store, UInt8(key.provider.rawValue), track, timestamp)
            guard hit.found else { return nil }
            guard let pointer = hit.value else { return .notFound }
            return .found(Unmanaged<CachedLyrics>.fromOpaque(pointer).takeUnretainedValue().value)
        }
    }

    private func remember(_ result: LyricsFetchResult, for key: LyricsCacheKey, generation: UInt64) {
        guard result != .transientFailure else { return }
        let timestamp = Self.milliseconds(now().timeIntervalSince1970)
        key.withTrack { track in
            let pointer = result.lyrics.map { Unmanaged.passRetained(CachedLyrics($0)).toOpaque() }
            sl_cache_put(
                store, UInt8(key.provider.rawValue), track, timestamp, generation, pointer, releaseCachedLyrics
            )
        }
    }

    private static func milliseconds(_ seconds: TimeInterval) -> UInt64 {
        let ms = seconds * 1_000
        guard ms > 0 else { return 0 }
        return ms < Double(UInt64.max) ? UInt64(ms) : .max
    }
}
