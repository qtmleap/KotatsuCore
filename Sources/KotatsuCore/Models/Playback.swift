import Foundation

/// How the stream is delivered. Raw values are Jellyfin's `PlayMethod` wire
/// names, reported on `/Sessions/Playing[/Progress]`.
public enum PlaybackPlayMethod: String, Sendable, Codable, Hashable {
    case directPlay = "DirectPlay"
    case directStream = "DirectStream"
    case transcode = "Transcode"
}

/// What to play and how. Unlike the positional `requestPlayback` arguments it
/// names the engine, which decides the DeviceProfile sent to the server.
public struct PlaybackRequest: Sendable, Hashable {
    public let itemId: String
    public let audioTrackId: Int?
    /// `nil` = server default, `-1` = explicitly off, `>= 0` = Jellyfin MediaStream index.
    public let subtitleTrackId: Int?
    public let startPositionSeconds: TimeInterval
    public let engine: DeviceProfileEngine

    public init(
        itemId: String,
        audioTrackId: Int? = nil,
        subtitleTrackId: Int? = nil,
        startPositionSeconds: TimeInterval = 0,
        engine: DeviceProfileEngine = .avPlayer
    ) {
        self.itemId = itemId
        self.audioTrackId = audioTrackId
        self.subtitleTrackId = subtitleTrackId
        self.startPositionSeconds = startPositionSeconds
        self.engine = engine
    }
}

public struct PlaybackSession: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let itemId: String
    public let mediaSourceId: String
    public let streamURL: URL
    public let isTranscoded: Bool
    public let audioTracks: [AudioTrackDescriptor]
    public let subtitleTracks: [SubtitleTrackDescriptor]
    public let playSessionId: String
    public let startPositionSeconds: TimeInterval
    public let playMethod: PlaybackPlayMethod
    /// The audio stream index that was requested; nil = server default.
    public let selectedAudioTrackId: Int?
    /// The subtitle stream index that was requested; nil = server default,
    /// `-1` = explicitly off.
    public let selectedSubtitleTrackId: Int?
    /// The engine the stream was resolved for. Another one may not play it.
    public let engine: DeviceProfileEngine
    /// Whether the server renders a subtitle into the video of this stream. It
    /// is then always visible and is not a track the player can select.
    public let isSubtitleBurnedIn: Bool

    /// `playMethod` defaults to what `isTranscoded` implies.
    public init(
        id: String,
        itemId: String,
        mediaSourceId: String,
        streamURL: URL,
        isTranscoded: Bool,
        audioTracks: [AudioTrackDescriptor] = [],
        subtitleTracks: [SubtitleTrackDescriptor] = [],
        playSessionId: String,
        startPositionSeconds: TimeInterval = 0,
        playMethod: PlaybackPlayMethod? = nil,
        selectedAudioTrackId: Int? = nil,
        selectedSubtitleTrackId: Int? = nil,
        engine: DeviceProfileEngine = .avPlayer,
        isSubtitleBurnedIn: Bool = false
    ) {
        self.id = id
        self.itemId = itemId
        self.mediaSourceId = mediaSourceId
        self.streamURL = streamURL
        self.isTranscoded = isTranscoded
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.playSessionId = playSessionId
        self.startPositionSeconds = startPositionSeconds
        self.playMethod = playMethod ?? (isTranscoded ? .transcode : .directPlay)
        self.selectedAudioTrackId = selectedAudioTrackId
        self.selectedSubtitleTrackId = selectedSubtitleTrackId
        self.engine = engine
        self.isSubtitleBurnedIn = isSubtitleBurnedIn
    }

    /// Accepts sessions encoded before `playMethod`, the selected
    /// tracks, `engine` or `isSubtitleBurnedIn` existed.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            itemId: try c.decode(String.self, forKey: .itemId),
            mediaSourceId: try c.decode(String.self, forKey: .mediaSourceId),
            streamURL: try c.decode(URL.self, forKey: .streamURL),
            isTranscoded: try c.decode(Bool.self, forKey: .isTranscoded),
            audioTracks: try c.decode([AudioTrackDescriptor].self, forKey: .audioTracks),
            subtitleTracks: try c.decode([SubtitleTrackDescriptor].self, forKey: .subtitleTracks),
            playSessionId: try c.decode(String.self, forKey: .playSessionId),
            startPositionSeconds: try c.decode(TimeInterval.self, forKey: .startPositionSeconds),
            playMethod: try c.decodeIfPresent(PlaybackPlayMethod.self, forKey: .playMethod),
            selectedAudioTrackId: try c.decodeIfPresent(Int.self, forKey: .selectedAudioTrackId),
            selectedSubtitleTrackId: try c.decodeIfPresent(
                Int.self, forKey: .selectedSubtitleTrackId),
            engine: try c.decodeIfPresent(DeviceProfileEngine.self, forKey: .engine) ?? .avPlayer,
            isSubtitleBurnedIn: try c.decodeIfPresent(Bool.self, forKey: .isSubtitleBurnedIn)
                ?? false
        )
    }
}

public enum PlaybackProgressEvent: Sendable, Codable, Hashable {
    case started
    case progress(positionSeconds: TimeInterval, isPaused: Bool)
    case stopped(positionSeconds: TimeInterval)
}
