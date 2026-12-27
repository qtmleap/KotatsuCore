import Alamofire
import Foundation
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

    public init(
        http: JellyfinHTTPClient,
        deviceProfileBuilder: DeviceProfileBuilder = DeviceProfileBuilder()
    ) {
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
        try await resolvePlayback(
            PlaybackRequest(
                itemId: itemId,
                audioTrackId: audioTrackId,
                subtitleTrackId: subtitleTrackId,
                startPositionSeconds: startPositionSeconds,
                engine: .avPlayer
            ))
    }

    public func resolvePlayback(_ request: PlaybackRequest) async throws -> PlaybackSession {
        let uid = try userId
        let itemId = request.itemId
        // The same builder must describe the client and judge the answer, or a
        // source the profile invited would be rejected here.
        let builder = deviceProfileBuilder.forEngine(request.engine)

        let response = try await http.send(
            PlaybackInfoRequest(
                itemId: itemId,
                userId: uid,
                maxStreamingBitrate: builder.maxStreamingBitrate,
                deviceProfile: builder.build(),
                audioStreamIndex: request.audioTrackId,
                subtitleStreamIndex: request.subtitleTrackId,
                startPositionTicks: PlaybackTicks.ticks(fromSeconds: request.startPositionSeconds)
            ))

        guard let sources = response.mediaSources else {
            throw JellyfinAPIError.missingField("MediaSources")
        }
        let selection = try selectPlayback(from: sources, using: builder)
        let source = selection.source
        let playSessionId = response.playSessionId ?? UUID().uuidString

        let streamURL: URL
        let playMethod: PlaybackPlayMethod
        let isSubtitleBurnedIn: Bool
        switch selection.route {
        case .directPlay:
            streamURL = try directPlayURL(
                itemId: itemId, sourceId: source.id, playSessionId: playSessionId)
            playMethod = .directPlay
            isSubtitleBurnedIn = false
        case .transcode(let transcodingURL):
            streamURL = try composeTranscodeURL(transcodingURL)
            playMethod = .transcode
            isSubtitleBurnedIn = Self.burnsInSubtitle(streamURL)
        case .directStream:
            streamURL = try directPlayURL(
                itemId: itemId,
                sourceId: source.id,
                playSessionId: playSessionId,
                staticStream: false,
                trackQuery: directStreamTrackQuery(for: request, source: source)
            )
            playMethod = .directStream
            isSubtitleBurnedIn = Self.burnsInSubtitle(streamURL)
        }

        return PlaybackSession(
            id: playSessionId,
            itemId: itemId,
            mediaSourceId: source.id,
            streamURL: streamURL,
            isTranscoded: playMethod == .transcode,
            audioTracks: source.audioStreams.map { $0.toAudio() },
            subtitleTracks: source.subtitleStreams.map { $0.toSubtitle(server: http.server) },
            playSessionId: playSessionId,
            startPositionSeconds: request.startPositionSeconds,
            playMethod: playMethod,
            selectedAudioTrackId: request.audioTrackId,
            selectedSubtitleTrackId: request.subtitleTrackId,
            engine: request.engine,
            isSubtitleBurnedIn: isSubtitleBurnedIn
        )
    }

    func selectPlayback(from sources: [MediaSourceDTO]) throws -> Selection {
        try selectPlayback(from: sources, using: deviceProfileBuilder)
    }

    func selectPlayback(
        from sources: [MediaSourceDTO], using builder: DeviceProfileBuilder
    ) throws -> Selection {
        guard !sources.isEmpty else { throw JellyfinAPIError.missingField("MediaSources") }
        func isCompatible(_ source: MediaSourceDTO) -> Bool {
            source.container.map(builder.supportsDirectPlay(container:)) == true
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

    /// The explicit track choices of a remuxed stream, which carries only the
    /// tracks the server picks. Nothing is sent for a server default.
    ///
    /// `SubtitleMethod` is left out for a chosen subtitle: the server then burns
    /// it in, the one delivery every progressive container and engine supports.
    /// libVLC loads a subtitle with a delivery URL itself, so asking for it here
    /// as well would show it twice. AVPlayer cannot, so it needs the burn-in.
    private func directStreamTrackQuery(
        for request: PlaybackRequest, source: MediaSourceDTO
    ) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        if let audio = request.audioTrackId {
            items.append(URLQueryItem(name: "AudioStreamIndex", value: String(audio)))
        }
        guard let subtitle = request.subtitleTrackId else { return items }
        let isLoadedByPlayer =
            request.engine == .vlcKit
            && source.subtitleStreams.contains {
                $0.index == subtitle && $0.deliveryUrl?.isEmpty == false
            }
        if !isLoadedByPlayer {
            items.append(URLQueryItem(name: "SubtitleStreamIndex", value: String(subtitle)))
        }
        if subtitle < 0 {
            items.append(URLQueryItem(name: "SubtitleMethod", value: "Drop"))
        }
        return items
    }

    /// Whether the server renders a subtitle into the video of this non-static
    /// stream. The URL is what it acts on: it names the subtitle and its
    /// delivery, also for one the server chose by default. Without a method,
    /// progressive streams are burned in and HLS ones are not.
    static func burnsInSubtitle(_ url: URL) -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.last { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        guard let index = value("SubtitleStreamIndex").flatMap({ Int($0) }), index >= 0 else {
            return false
        }
        guard let method = value("SubtitleMethod"), !method.isEmpty else {
            return url.pathExtension.lowercased() != "m3u8"
        }
        return method.caseInsensitiveCompare("Encode") == .orderedSame
    }

    private func directPlayURL(
        itemId: String, sourceId: String, playSessionId: String, staticStream: Bool = true,
        trackQuery: [URLQueryItem] = []
    ) throws -> URL {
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
        comps.queryItems = items + trackQuery
        guard let url = comps.url else { throw JellyfinAPIError.invalidURL }
        return url
    }

    func composeTranscodeURL(_ transcodingUrl: String) throws -> URL {
        try ServerRelativeURL.resolve(transcodingUrl, against: http.server.url)
    }

    // MARK: - Reporting

    public func reportStarted(session: PlaybackSession) async {
        let body = PlaybackStartInfoDTO(
            itemId: session.itemId,
            mediaSourceId: session.mediaSourceId,
            playSessionId: session.playSessionId,
            audioStreamIndex: session.selectedAudioTrackId,
            subtitleStreamIndex: session.selectedSubtitleTrackId,
            playMethod: session.playMethod.rawValue,
            canSeek: true,
            positionTicks: PlaybackTicks.ticks(fromSeconds: session.startPositionSeconds)
        )
        do {
            _ = try await http.send(ReportPlaybackStartRequest(payload: body))
        } catch {
            logger.warning("reportStarted failed: \(String(describing: error), privacy: .public)")
        }
    }

    public func reportProgress(
        session: PlaybackSession, positionSeconds: TimeInterval, isPaused: Bool
    ) async {
        let body = PlaybackProgressInfoDTO(
            itemId: session.itemId,
            mediaSourceId: session.mediaSourceId,
            playSessionId: session.playSessionId,
            positionTicks: PlaybackTicks.ticks(fromSeconds: positionSeconds),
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

    public func reportStopped(
        session: PlaybackSession, positionSeconds: TimeInterval, failed: Bool
    ) async {
        do {
            try await reportStoppedThrowing(
                session: session, positionSeconds: positionSeconds, failed: failed)
        } catch {
            logger.warning("reportStopped failed: \(String(describing: error), privacy: .public)")
        }
    }

    public func reportStoppedThrowing(
        session: PlaybackSession, positionSeconds: TimeInterval, failed: Bool
    ) async throws {
        let body = PlaybackStopInfoDTO(
            itemId: session.itemId,
            mediaSourceId: session.mediaSourceId,
            playSessionId: session.playSessionId,
            positionTicks: PlaybackTicks.ticks(fromSeconds: positionSeconds),
            failed: failed
        )
        _ = try await http.send(ReportPlaybackStopRequest(payload: body))
    }
}
