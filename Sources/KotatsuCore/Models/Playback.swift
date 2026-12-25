import Foundation

/// How the stream is delivered. Raw values are Jellyfin's `PlayMethod` wire
/// names, reported on `/Sessions/Playing[/Progress]`.
public enum PlaybackPlayMethod: String, Sendable, Codable, Hashable {
    case directPlay = "DirectPlay"
    case directStream = "DirectStream"
    case transcode = "Transcode"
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
        playMethod: PlaybackPlayMethod? = nil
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
    }

    /// Accepts sessions encoded before `playMethod` existed.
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
            playMethod: try c.decodeIfPresent(PlaybackPlayMethod.self, forKey: .playMethod)
        )
    }
}

public enum PlaybackProgressEvent: Sendable, Codable, Hashable {
    case started
    case progress(positionSeconds: TimeInterval, isPaused: Bool)
    case stopped(positionSeconds: TimeInterval)
}
