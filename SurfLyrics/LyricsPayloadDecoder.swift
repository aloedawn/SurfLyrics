import Foundation
import os

actor LyricsPayloadDecoder {
    private enum Source: UInt8 {
        case exact, search, musixmatch
    }

    private let signposter = OSSignposter(
        subsystem: "com.aloedawn.surflyrics",
        category: "LyricsDecoding"
    )

    func decodeLRCLIB(_ data: Data) -> LyricsFetchResult {
        let interval = signposter.beginInterval("LRCLIBDecode")
        defer { signposter.endInterval("LRCLIBDecode", interval) }
        return decode(.exact, data).result
    }

    func decodeLRCLIBSearch(_ data: Data, expectedTrack: MusicTrack) -> LyricsFetchResult {
        let interval = signposter.beginInterval("LRCLIBSearchDecode")
        defer { signposter.endInterval("LRCLIBSearchDecode", interval) }
        return decode(.search, data, track: expectedTrack).result
    }

    func decodeMusixmatch(_ data: Data, expectedTrack: MusicTrack) -> LyricsFetchResult {
        evaluateMusixmatch(data, expectedTrack: expectedTrack).result
    }

    func evaluateMusixmatch(
        _ data: Data,
        expectedTrack: MusicTrack
    ) -> (requiresTokenRefresh: Bool, result: LyricsFetchResult) {
        let interval = signposter.beginInterval("MusixmatchDecode")
        defer { signposter.endInterval("MusixmatchDecode", interval) }
        return decode(.musixmatch, data, track: expectedTrack)
    }

    func decodeMusixmatchToken(_ data: Data) -> String? {
        let payload = data.withUnsafeBytes { bytes in
            SurfCore.data(sl_musixmatch_token(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
        }
        return try? JSONDecoder().decode(String.self, from: payload)
    }

    func musixmatchRequiresTokenRefresh(_ data: Data) -> Bool {
        decode(.musixmatch, data).requiresTokenRefresh
    }

    private func decode(
        _ source: Source, _ data: Data, track: MusicTrack? = nil
    ) -> (requiresTokenRefresh: Bool, result: LyricsFetchResult) {
        let metadata = track.map { SurfCore.trackData($0) } ?? Data("{}".utf8)
        var refresh = false
        let result = data.withUnsafeBytes { bytes in
            metadata.withUnsafeBytes { expected in
                SurfCore.collectLines { context, receive in
                    sl_provider_decode(
                        source.rawValue, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                        expected.bindMemory(to: UInt8.self).baseAddress, expected.count, &refresh,
                        context, receive
                    )
                }
            }
        }
        return (refresh, result)
    }
}
