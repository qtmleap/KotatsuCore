import Foundation
import Alamofire
import os

/// Real `PlaybackService`. Wraps the two-phase Jellyfin playback flow:
///
/// 1. `POST /Items/{itemId}/PlaybackInfo` with our DeviceProfile so the
///    server can choose between direct play, direct stream, and transcode.
/// 2. Build the actual stream URL from the returned `MediaSource`.
///
/// Playback reporting (`/Sessions/Playing[/Progress|/Stopped]`) then keeps
/// "continue watching" and "next episode" shelves accurate.
public struct JellyfinPlaybackService: PlaybackService {
    enum Route: Equatable {
        case directPlay
        case transcode(String)
        case directStream
    }

    struct Selection {
        let source: MediaSourceDTO
        let route: Route
    }

    private let http: JellyfinHTTPClient
    private let deviceProfileBuilder: DeviceProfileBuilder
    private let logger = Logger(subsystem: "app.jellyfin.tvos", category: "playback")

    public init(http: JellyfinHTTPClient, deviceProfileBuilder: DeviceProfileBuilder = DeviceProfileBuilder()) {
        self.http = http
        self.deviceProfileBuilder = deviceProfileBuilder
    }

    private var userId: String {
        get throws {
            guard let id = http.userId, !id.isEmpty else { throw JellyfinAPIError.unauthorized }
            return id
        }
    }

    public func requestPlayback(
        itemId: String,
        audioTrackId: Int?,
        subtitleTrackId: Int?,
        startPositionSeconds: TimeInterval
    ) async throws -> PlaybackSession {
        let uid = try userId
        let profile = deviceProfileBuilder.build()

        let response = try await http.send(PlaybackInfoRequest(
            itemId: itemId,
            userId: uid,
            maxStreamingBitrate: deviceProfileBuilder.maxStreamingBitrate,
            deviceProfile: profile,
            audioStreamIndex: audioTrackId,
            subtitleStreamIndex: subtitleTrackId,
            startPositionTicks: Int64(startPositionSeconds * 10_000_000)
        ))

        guard let sources = response.mediaSources else {
            throw JellyfinAPIError.missingField("MediaSources")
        }
        let selection = try selectPlayback(from: sources)
        let source = selection.source
        let playSessionId = response.playSessionId ?? UUID().uuidString

        let streamURL: URL
        let playMethod: PlaybackPlayMethod
        switch selection.route {
        case .directPlay:
            streamURL = try directPlayURL(itemId: itemId, sourceId: source.id, playSessionId: playSessionId)
            playMethod = .directPlay
        case .transcode(let transcodingURL):
            streamURL = try composeTranscodeURL(transcodingURL)
            playMethod = .transcode
        case .directStream:
            streamURL = try directPlayURL(
                itemId: itemId,
                sourceId: source.id,
                playSessionId: playSessionId,
                staticStream: false
            )
            playMethod = .directStream
        }

        return PlaybackSession(
            id: playSessionId,
            itemId: itemId,
            mediaSourceId: source.id,
            streamURL: streamURL,
            isTranscoded: playMethod == .transcode,
            audioTracks: source.audioStreams.map { $0.toAudio() },
            subtitleTracks: source.subtitleStreams.map { $0.toSubtitle() },
            playSessionId: playSessionId,
            startPositionSeconds: startPositionSeconds,
            playMethod: playMethod
        )
    }

    func selectPlayback(from sources: [MediaSourceDTO]) throws -> Selection {
        guard !sources.isEmpty else { throw JellyfinAPIError.missingField("MediaSources") }
        func isCompatible(_ source: MediaSourceDTO) -> Bool {
            source.container.map(deviceProfileBuilder.supportsDirectPlay(container:)) == true
        }
        if let source = sources.first(where: {
            $0.supportsDirectPlay == true && isCompatible($0)
        }) {
            return Selection(source: source, route: .directPlay)
        }
        for source in sources {
            if let url = source.transcodingUrl,
                !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return Selection(source: source, route: .transcode(url))
            }
        }
        if let source = sources.first(where: {
            $0.supportsDirectStream == true && isCompatible($0)
        }) {
            return Selection(source: source, route: .directStream)
        }
        throw JellyfinAPIError.server(
            status: 415, body: "No playable stream in PlaybackInfo response")
    }

    private func directPlayURL(itemId: String, sourceId: String, playSessionId: String, staticStream: Bool = true) throws -> URL {
        guard let token = http.accessToken else { throw JellyfinAPIError.unauthorized }
        guard var comps = URLComponents(url: http.server.url, resolvingAgainstBaseURL: false) else {
            throw JellyfinAPIError.invalidURL
        }
        var basePath = http.server.url.path
        if basePath.hasSuffix("/") { basePath.removeLast() }
        comps.path = basePath + "/Videos/\(itemId)/stream"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "MediaSourceId", value: sourceId),
            URLQueryItem(name: "PlaySessionId", value: playSessionId),
            URLQueryItem(name: "DeviceId", value: http.deviceId),
            URLQueryItem(name: "ApiKey", value: token),
        ]
        if staticStream {
            items.append(URLQueryItem(name: "Static", value: "true"))
        }
        comps.queryItems = items
        guard let url = comps.url else { throw JellyfinAPIError.invalidURL }
        return url
    }

    func composeTranscodeURL(_ transcodingUrl: String) throws -> URL {
        // TranscodingUrl is server-relative (starts with "/videos/...").
        // Absolute URLs are rare but supported.
        if transcodingUrl.lowercased().hasPrefix("http") {
            guard let url = URL(string: transcodingUrl) else { throw JellyfinAPIError.invalidURL }
            return url
        }
        guard var comps = URLComponents(url: http.server.url, resolvingAgainstBaseURL: false) else {
            throw JellyfinAPIError.invalidURL
        }
        var basePath = comps.percentEncodedPath
        if basePath.hasSuffix("/") { basePath.removeLast() }
        let parts = transcodingUrl.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(parts[0])
        // The `percentEncoded*` setters trap on a character that is illegal in
        // that component, so escape whatever the server left raw first.
        comps.percentEncodedPath =
            basePath + Self.escapingInvalid(
                path.hasPrefix("/") ? path : "/" + path, allowed: .urlPathAllowed)
        comps.percentEncodedQuery =
            parts.count > 1
            ? Self.escapingInvalid(String(parts[1]), allowed: .urlQueryAllowed) : nil
        comps.fragment = nil
        guard let url = comps.url else { throw JellyfinAPIError.invalidURL }
        return url
    }

    /// Percent-encodes everything outside `allowed` while keeping valid `%XX`
    /// escapes as they are, so an already-encoded string is not encoded twice.
    private static func escapingInvalid(_ raw: String, allowed: CharacterSet) -> String {
        let bytes = Array(raw.utf8)
        func isHexDigit(at index: Int) -> Bool {
            index < bytes.count && Character(UnicodeScalar(bytes[index])).isHexDigit
        }
        var out = ""
        for (i, byte) in bytes.enumerated() {
            let scalar = UnicodeScalar(byte)
            let isEscape = scalar == "%" && isHexDigit(at: i + 1) && isHexDigit(at: i + 2)
            if isEscape || (scalar.isASCII && allowed.contains(scalar)) {
                out.unicodeScalars.append(scalar)
            } else {
                out += String(format: "%%%02X", Int(byte))
            }
        }
        return out
    }

    // MARK: - Reporting

    public func reportStarted(session: PlaybackSession) async {
        let body = PlaybackStartInfoDTO(
            itemId: session.itemId,
            mediaSourceId: session.mediaSourceId,
            playSessionId: session.playSessionId,
            audioStreamIndex: nil,
            subtitleStreamIndex: nil,
            playMethod: session.playMethod.rawValue,
            canSeek: true,
            positionTicks: Int64(session.startPositionSeconds * 10_000_000)
        )
        do {
            _ = try await http.send(ReportPlaybackStartRequest(payload: body))
        } catch {
            logger.warning("reportStarted failed: \(String(describing: error), privacy: .public)")
        }
    }

    public func reportProgress(session: PlaybackSession, positionSeconds: TimeInterval, isPaused: Bool) async {
        let body = PlaybackProgressInfoDTO(
            itemId: session.itemId,
            mediaSourceId: session.mediaSourceId,
            playSessionId: session.playSessionId,
            positionTicks: Int64(positionSeconds * 10_000_000),
            isPaused: isPaused,
            isMuted: false,
            playMethod: session.playMethod.rawValue,
            canSeek: true,
            eventName: "TimeUpdate"
        )
        do {
            _ = try await http.send(ReportPlaybackProgressRequest(payload: body))
        } catch {
            logger.debug("reportProgress failed: \(String(describing: error), privacy: .public)")
        }
    }

    public func reportStopped(session: PlaybackSession, positionSeconds: TimeInterval, failed: Bool) async {
        let body = PlaybackStopInfoDTO(
            itemId: session.itemId,
            mediaSourceId: session.mediaSourceId,
            playSessionId: session.playSessionId,
            positionTicks: Int64(positionSeconds * 10_000_000),
            failed: failed
        )
        do {
            _ = try await http.send(ReportPlaybackStopRequest(payload: body))
        } catch {
            logger.warning("reportStopped failed: \(String(describing: error), privacy: .public)")
        }
    }
}
