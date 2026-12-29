import Foundation

/// The Rust engine never owns a Swift string buffer. All borrowed calls are synchronous.
enum SurfCore {
    private struct Metadata: Encodable {
        let player, title, artist, album: String
        let duration_ms: Int
        let spotify_id: String?
    }

    static func trackData(_ track: MusicTrack) -> Data {
        let metadata = Metadata(
            player: track.source.displayName, title: track.name, artist: track.artist,
            album: track.album, duration_ms: track.durationMs,
            spotify_id: track.source == .spotify && track.itemKind == .track ? track.sourceTrackID : nil
        )
        return (try? JSONEncoder().encode(metadata)) ?? Data()
    }

    static func data(_ buffer: SLBuffer) -> Data {
        defer { sl_free(buffer) }
        guard let bytes = buffer.ptr, buffer.len > 0 else { return Data() }
        return Data(bytes: bytes, count: buffer.len)
    }

    /// The callback copies each borrowed UTF-8 slice before Rust releases the response.
    /// No pointer to the Swift array escapes withUnsafeMutablePointer.
    static func collectLines(
        _ produce: (UnsafeMutableRawPointer, SLLineReceiver) -> Int32
    ) -> LyricsFetchResult {
        var lines = [LyricsLine]()
        let count = withUnsafeMutablePointer(to: &lines) { result in
            produce(result) { context, time, bytes, length, total in
                guard let context else { return }
                let output = context.assumingMemoryBound(to: [LyricsLine].self)
                if output.pointee.isEmpty { output.pointee.reserveCapacity(total) }
                let text = String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
                output.pointee.append(LyricsLine(timeMs: Int(time), text: text))
            }
        }
        guard Int(count) == lines.count else { return .transientFailure }
        return lines.isEmpty ? .notFound : .found(Lyrics(lines: lines))
    }

    static func decodeSpotify(_ payload: Data, track: MusicTrack) -> LyricsFetchResult {
        guard let id = track.sourceTrackID, payload.count <= 1_000_000 else { return .transientFailure }
        return payload.withUnsafeBytes { raw in
            var id = id
            return id.withUTF8 { key in
                collectLines { context, receive in
                    sl_spotify_decode(
                        raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
                        key.baseAddress, key.count, Int64(track.durationMs), context, receive
                    )
                }
            }
        }
    }

    static func isInstrumental(_ value: String) -> Bool {
        var text = value
        return text.withUTF8 { sl_instrumental($0.baseAddress, $0.count) }
    }

    static func progress(anchorMs: Int, elapsedMs: Int, durationMs: Int) -> Int {
        Int(sl_progress(Int64(anchorMs), Int64(elapsedMs), Int64(durationMs)))
    }

    static func syncIntervalMs(playing: Bool, loading: Bool, hasLyrics: Bool, durationMs: Int, positionMs: Int) -> Int {
        Int(sl_interval(playing, loading, hasLyrics, Int64(durationMs), Int64(positionMs)))
    }

    static func probePositionOnly(playing: Bool, loading: Bool, hasLyrics: Bool, durationMs: Int, positionMs: Int) -> Bool {
        sl_position_only(playing, loading, hasLyrics, Int64(durationMs), Int64(positionMs))
    }

    static func nextProvider(enabled: UInt8, after: Int) -> Int {
        Int(sl_next_provider(enabled, Int32(clamping: after)))
    }
}
