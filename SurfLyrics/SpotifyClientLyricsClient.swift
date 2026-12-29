import Foundation

protocol SpotifyClientLyricsProviding: Sendable {
    func fetch(for track: MusicTrack) async -> LyricsFetchResult
    func invalidateEndpoint() async
}

extension SpotifyClientLyricsProviding {
    func invalidateEndpoint() async {}
}

actor SpotifyClientLyricsClient: SpotifyClientLyricsProviding {
    static let port = SpotifyClientEndpoint.port
    private let session: URLSession
    private let bridgeSource: String?
    private let connection: (any SpotifyConnectionPreparing)?
    private let evaluator: (@Sendable (String) async throws -> Data)?
    private let warmupDelay: @Sendable () async throws -> Void
    private var cachedSocketURL: URL?

    init(
        connection: (any SpotifyConnectionPreparing)? = nil,
        evaluator: (@Sendable (String) async throws -> Data)? = nil,
        warmupDelay: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }
    ) {
        self.connection = connection
        self.evaluator = evaluator
        self.warmupDelay = warmupDelay
        session = SpotifyClientEndpoint.sharedSession
        bridgeSource = Bundle.main.url(forResource: "SpotifyClientBridge", withExtension: "js")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    func invalidateEndpoint() {
        cachedSocketURL = nil
    }

    func fetch(for track: MusicTrack) async -> LyricsFetchResult {
        guard track.source == .spotify, track.itemKind == .track,
            let id = track.sourceTrackID, Self.isValidTrackID(id)
        else { return .notFound }
        guard !Task.isCancelled, let bridgeSource else { return .transientFailure }
        if let connection {
            guard await connection.ensureReady(for: track), !Task.isCancelled else { return .transientFailure }
        }

        for attempt in 0..<4 {
            let result: LyricsFetchResult
            do {
                let expression = "\(bridgeSource)(\"\(id)\")"
                let value: Data
                if let evaluator {
                    value = try await evaluator(expression)
                } else {
                    value = try await evaluate(expression)
                }
                try Task.checkCancellation()
                result = Self.decode(value, expectedTrack: track)
            } catch {
                // Do not log CDP responses or request objects, which can contain client internals.
                result = .transientFailure
            }
            guard !Task.isCancelled else { return .transientFailure }
            // The page can appear in CDP before Spotify's authenticated lyrics client is ready.
            guard result == .transientFailure, attempt < 3,
                let connection, await connection.isWarmingUp else { return result }
            do { try await warmupDelay() } catch { return .transientFailure }
        }
        return .transientFailure
    }

    private func evaluate(_ expression: String) async throws -> Data {
        if let socketURL = cachedSocketURL {
            do {
                return try await evaluate(expression, socketURL: socketURL)
            } catch {
                cachedSocketURL = nil
                try Task.checkCancellation()
            }
        }
        let freshSocketURL = try await SpotifyClientEndpoint.debuggerURL(using: session)
        cachedSocketURL = freshSocketURL
        try Task.checkCancellation()
        do {
            return try await evaluate(expression, socketURL: freshSocketURL)
        } catch {
            cachedSocketURL = nil
            throw error
        }
    }

    private func evaluate(_ expression: String, socketURL: URL) async throws -> Data {
        let socket = session.webSocketTask(with: socketURL)
        socket.maximumMessageSize = 1_000_000
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        // CDP's evaluation timeout alone does not reliably bound a pending JS Promise.
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: .seconds(10))
                socket.cancel(with: .goingAway, reason: nil)
            } catch {}
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            let request: [String: Any] = [
                "id": 1, "method": "Runtime.evaluate",
                "params": [
                    "expression": expression, "awaitPromise": true,
                    "returnByValue": true, "timeout": 9_000,
                ],
            ]
            let requestData = try JSONSerialization.data(withJSONObject: request)
            try await socket.send(.string(String(decoding: requestData, as: UTF8.self)))
            while !Task.isCancelled {
                let message = try await socket.receive()
                let bytes: Data
                switch message {
                case let .data(data): bytes = data
                case let .string(text): bytes = Data(text.utf8)
                @unknown default: throw SpotifyClientBridgeError.invalidResponse
                }
                guard let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
                else { throw SpotifyClientBridgeError.invalidResponse }
                guard envelope["id"] as? Int == 1 else { continue }
                guard envelope["error"] == nil,
                    let result = envelope["result"] as? [String: Any],
                    result["exceptionDetails"] == nil,
                    let remoteObject = result["result"] as? [String: Any],
                    let value = remoteObject["value"] as? [String: Any]
                else { throw SpotifyClientBridgeError.invalidResponse }
                return try JSONSerialization.data(withJSONObject: value)
            }
            throw CancellationError()
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    nonisolated static func isValidTrackID(_ id: String) -> Bool {
        id.utf8.count == 22 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    nonisolated static func decode(_ data: Data, expectedTrack: MusicTrack) -> LyricsFetchResult {
        SurfCore.decodeSpotify(data, track: expectedTrack)
    }
}
