import Foundation
import os

@MainActor
final class LRCLIBClient {
    private enum ResponseResult {
        case success(Data)
        case notFound
        case transientFailure
    }

    private static let userAgent: String = {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "unknown"
        return "SurfLyrics/\(version) (https://github.com/aloedawn/SurfLyrics)"
    }()

    private let urlSession: URLSession
    private let decoder: LyricsPayloadDecoder
    private let logger = Logger(subsystem: "com.aloedawn.surflyrics", category: "LRCLIB")
    private let minimumRequestInterval: TimeInterval = 0.25
    private var retryNotBefore: Date?
    private var lastRequestStartedAt: Date?

    init(urlSession: URLSession, decoder: LyricsPayloadDecoder) {
        self.urlSession = urlSession
        self.decoder = decoder
    }

    func fetch(for track: MusicTrack) async -> LyricsFetchResult {
        let exact = await fetchExact(for: track)
        guard !Task.isCancelled else { return .transientFailure }
        guard exact == .notFound else { return exact }

        let artistSearch = await search(for: track, includeArtist: true)
        guard !Task.isCancelled else { return .transientFailure }
        guard artistSearch == .notFound else { return artistSearch }

        let titleSearch = await search(for: track, includeArtist: false)
        return Task.isCancelled ? .transientFailure : titleSearch
    }

    private enum Step: UInt8 {
        case exact, artistSearch, titleSearch, album
    }

    private struct Lookup: Decodable {
        let endpoint: String
        let parameters: [String: String]
    }

    private static func lookup(_ step: Step, for track: MusicTrack) -> Data {
        SurfCore.trackData(track).withUnsafeBytes { bytes in
            SurfCore.data(sl_lrclib_query(
                step.rawValue, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count
            ))
        }
    }

    static func exactLookupAlbum(for track: MusicTrack) -> String {
        (try? JSONDecoder().decode(String.self, from: lookup(.album, for: track))) ?? ""
    }

    func fetchExact(for track: MusicTrack) async -> LyricsFetchResult {
        await fetch(.exact, for: track)
    }

    func search(for track: MusicTrack, includeArtist: Bool) async -> LyricsFetchResult {
        await fetch(includeArtist ? .artistSearch : .titleSearch, for: track)
    }

    private func fetch(_ step: Step, for track: MusicTrack) async -> LyricsFetchResult {
        guard !Task.isCancelled else { return .transientFailure }
        guard let lookup = try? JSONDecoder().decode(Lookup.self, from: Self.lookup(step, for: track))
        else { return .notFound }
        var components = URLComponents(string: "https://lrclib.net/api/")!
        components.path += lookup.endpoint
        // Stable parameter ordering also keeps URLSession cache keys deterministic.
        components.queryItems = lookup.parameters.sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        guard let request = request(from: components) else { return .transientFailure }
        switch await responseData(for: request) {
        case let .success(data):
            if step == .exact { return await decoder.decodeLRCLIB(data) }
            return await decoder.decodeLRCLIBSearch(data, expectedTrack: track)
        case .notFound:
            return .notFound
        case .transientFailure:
            return .transientFailure
        }
    }

    private func request(from components: URLComponents) -> URLRequest? {
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.cachePolicy = .useProtocolCachePolicy
        request.timeoutInterval = 10.0
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    private func responseData(for request: URLRequest) async -> ResponseResult {
        guard !Task.isCancelled else { return .transientFailure }
        if let retryNotBefore, retryNotBefore > Date() {
            return .transientFailure
        }
        retryNotBefore = nil
        guard await waitForRequestSlot() else { return .transientFailure }
        if let retryNotBefore, retryNotBefore > Date() {
            return .transientFailure
        }
        retryNotBefore = nil

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return .transientFailure
            }
            if httpResponse.statusCode == 404 {
                return .notFound
            }
            if httpResponse.statusCode == 429 {
                let retryAfter = Self.retryDelay(httpResponse.value(forHTTPHeaderField: "Retry-After"))
                retryNotBefore = Date().addingTimeInterval(retryAfter)
                logger.error("LRCLIB rate limit reached")
                return .transientFailure
            }
            guard httpResponse.statusCode == 200 else {
                logger.error("LRCLIB returned a non-success status")
                return .transientFailure
            }
            return .success(data)
        } catch {
            if !Task.isCancelled {
                logger.error("LRCLIB request failed")
            }
            return .transientFailure
        }
    }

    private static func retryDelay(_ header: String?) -> TimeInterval {
        guard let header else { return 60 }
        if let seconds = TimeInterval(header), seconds.isFinite {
            return max(1, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return max(1, formatter.date(from: header)?.timeIntervalSinceNow ?? 60)
    }

    private func waitForRequestSlot() async -> Bool {
        while !Task.isCancelled {
            let now = Date()
            if let lastRequestStartedAt {
                let delay = lastRequestStartedAt
                    .addingTimeInterval(minimumRequestInterval)
                    .timeIntervalSince(now)
                if delay > 0 {
                    do {
                        try await Task.sleep(
                            nanoseconds: UInt64((delay * 1_000_000_000).rounded())
                        )
                    } catch {
                        return false
                    }
                    continue
                }
            }
            lastRequestStartedAt = Date()
            return true
        }
        return false
    }
}
