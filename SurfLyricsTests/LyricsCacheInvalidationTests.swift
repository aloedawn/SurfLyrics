import Foundation
import XCTest
@testable import SurfLyrics

@MainActor
final class LyricsCacheInvalidationTests: XCTestCase {
    func testInvalidationDetachesOldRequestAndRejectsLateSuccess() async {
        let cache = LyricsCache()
        let track = track("제목")
        let key = LyricsCacheKey(provider: .lrclib, track: track)
        var pending: CheckedContinuation<LyricsFetchResult, Never>?
        let old = Task {
            await cache.value(for: key) {
                await withCheckedContinuation { pending = $0 }
            }
        }
        guard await eventually({ pending != nil }) else {
            old.cancel()
            return XCTFail("Initial request did not start")
        }
        cache.invalidate(for: self.track("Original"))
        let fresh = LyricsFetchResult.found(Lyrics(lines: [.init(timeMs: 10, text: "fresh")]))
        var didReload = false
        let retry = Task {
            let result = await cache.value(for: key) { fresh }
            didReload = true
            return result
        }
        let completedIndependently = await eventually { didReload }
        pending?.resume(returning: .found(Lyrics(lines: [])))
        let reloaded = await retry.value
        XCTAssertTrue(completedIndependently)
        XCTAssertEqual(reloaded, fresh)
        let oldValue = await old.value
        XCTAssertEqual(oldValue, .transientFailure)
        let cached = await cache.value(for: key) { .notFound }
        XCTAssertEqual(cached, fresh)
    }

    func testLateNotFoundDoesNotRepopulateAfterInvalidation() async {
        let cache = LyricsCache()
        let key = LyricsCacheKey(provider: .spotifyClient, track: track("제목"))
        var pending: CheckedContinuation<LyricsFetchResult, Never>?
        let old = Task {
            await cache.value(for: key) {
                await withCheckedContinuation { pending = $0 }
            }
        }
        guard await eventually({ pending != nil }) else {
            old.cancel()
            return XCTFail("Initial request did not start")
        }
        cache.invalidate(for: track("Original"))
        pending?.resume(returning: .notFound)
        _ = await old.value
        let fresh = await cache.value(for: key) { .found(Lyrics(lines: [])) }
        XCTAssertEqual(fresh, .found(Lyrics(lines: [])))
    }

    func testNegativeKeysNormalizeTextAndPreserveEmbeddedNulls() async {
        let cache = LyricsCache()
        let original = LyricsCacheKey(provider: .lrclib, track: track(" Café\u{0}x "))
        let equivalent = LyricsCacheKey(provider: .lrclib, track: track("Cafe\u{301}\u{0}x"))
        let other = LyricsCacheKey(provider: .lrclib, track: track("Café\u{0}y"))
        _ = await cache.value(for: original) { .notFound }
        let hit = await cache.value(for: equivalent) { .transientFailure }
        let miss = await cache.value(for: other) { .transientFailure }
        XCTAssertEqual(hit, .notFound)
        XCTAssertEqual(miss, .transientFailure)
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<1_000 {
            if condition() { return true }
            await Task.yield()
        }
        return false
    }

    private func track(_ name: String) -> MusicTrack {
        MusicTrack(source: .spotify, sourceTrackID: "StableID", name: name, artist: "Artist",
                   album: "Album", durationMs: 180_000, progressMs: 0, isPlaying: true)
    }
}
