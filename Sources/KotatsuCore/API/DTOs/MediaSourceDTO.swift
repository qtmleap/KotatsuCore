import Foundation

public struct MediaSourceDTO: Codable, Sendable, Hashable {
    public let id: String
    public let container: String?
    public let name: String?
    public let mediaStreams: [MediaStreamDTO]?
    public let bitrate: Int?
    public let size: Int64?

    // Playback decision flags — populated by /Items/{id}/PlaybackInfo.
    public let supportsDirectPlay: Bool?
    public let supportsDirectStream: Bool?
    public let supportsTranscoding: Bool?
    public let transcodingUrl: String?
    public let transcodingSubProtocol: String?
    public let transcodingContainer: String?

    private enum CodingKeys: String, CodingKey {
        case id = "Id"
        case container = "Container"
        case name = "Name"
        case mediaStreams = "MediaStreams"
        case bitrate = "Bitrate"
        case size = "Size"
        case supportsDirectPlay = "SupportsDirectPlay"
        case supportsDirectStream = "SupportsDirectStream"
        case supportsTranscoding = "SupportsTranscoding"
        case transcodingUrl = "TranscodingUrl"
        case transcodingSubProtocol = "TranscodingSubProtocol"
        case transcodingContainer = "TranscodingContainer"
    }

    public var videoStream: MediaStreamDTO? {
        mediaStreams?.first { $0.type?.lowercased() == "video" }
    }

    public var audioStreams: [MediaStreamDTO] {
        (mediaStreams ?? []).filter { $0.type?.lowercased() == "audio" }
    }

    public var subtitleStreams: [MediaStreamDTO] {
        (mediaStreams ?? []).filter { $0.type?.lowercased() == "subtitle" }
    }

    /// Without a server, external subtitle URLs cannot be resolved and stay nil.
    public func toDomain() -> MediaSourceInfo { makeDomain(server: nil) }

    public func toDomain(server: Server) -> MediaSourceInfo { makeDomain(server: server) }

    private func makeDomain(server: Server?) -> MediaSourceInfo {
        let video = videoStream
        return MediaSourceInfo(
            id: id,
            container: container,
            videoCodec: video?.codec,
            videoProfile: video?.profile,
            width: video?.width,
            height: video?.height,
            videoBitrate: video?.bitRate ?? bitrate,
            audioTracks: audioStreams.map { $0.toAudio() },
            subtitleTracks: subtitleStreams.map { $0.makeSubtitle(server: server) },
            videoRange: video?.videoRange,
            videoRangeType: video?.videoRangeType,
            bitDepth: video?.bitDepth,
            colorSpace: video?.colorSpace,
            pixelFormat: video?.pixelFormat,
            frameRate: video?.averageFrameRate,
            videoLevel: video?.level,
            fileSize: size
        )
    }
}

public struct MediaStreamDTO: Codable, Sendable, Hashable {
    public let index: Int?
    public let type: String?
    public let codec: String?
    public let profile: String?
    public let language: String?
    public let title: String?
    public let displayTitle: String?
    public let width: Int?
    public let height: Int?
    public let bitRate: Int?
    public let channels: Int?
    public let isDefault: Bool?
    public let isForced: Bool?
    public let isExternal: Bool?
    public let isTextSubtitleStream: Bool?
    /// Set by PlaybackInfo for externally delivered subtitles; normally
    /// server-relative, without the server's base path.
    public let deliveryUrl: String?

    // Colour / HDR / bit-depth. `videoRangeType` is the canonical HDR marker
    // Jellyfin computes server-side ("SDR" / "HDR10" / "HLG" / "DOVI" / …).
    public let colorRange: String?
    public let colorSpace: String?
    public let colorTransfer: String?
    public let colorPrimaries: String?
    public let bitDepth: Int?
    public let pixelFormat: String?
    public let videoRange: String?
    public let videoRangeType: String?
    public let level: Double?

    // Frame rate. `averageFrameRate` is the media's declared average; the
    // realtime and reference numbers exist for progressive / interlaced
    // adjustment but the average is what UI wants.
    public let averageFrameRate: Double?

    // Audio spatial ("None" / "DolbyAtmos" / "DTSX" / …). Non-"None" is what
    // signals Atmos-style playback in the UI.
    public let audioSpatialFormat: String?

    private enum CodingKeys: String, CodingKey {
        case index = "Index"
        case type = "Type"
        case codec = "Codec"
        case profile = "Profile"
        case language = "Language"
        case title = "Title"
        case displayTitle = "DisplayTitle"
        case width = "Width"
        case height = "Height"
        case bitRate = "BitRate"
        case channels = "Channels"
        case isDefault = "IsDefault"
        case isForced = "IsForced"
        case isExternal = "IsExternal"
        case isTextSubtitleStream = "IsTextSubtitleStream"
        case deliveryUrl = "DeliveryUrl"
        case colorRange = "ColorRange"
        case colorSpace = "ColorSpace"
        case colorTransfer = "ColorTransfer"
        case colorPrimaries = "ColorPrimaries"
        case bitDepth = "BitDepth"
        case pixelFormat = "PixelFormat"
        case videoRange = "VideoRange"
        case videoRangeType = "VideoRangeType"
        case level = "Level"
        case averageFrameRate = "AverageFrameRate"
        case audioSpatialFormat = "AudioSpatialFormat"
    }

    func toAudio() -> AudioTrackDescriptor {
        AudioTrackDescriptor(
            id: index ?? 0,
            language: language,
            codec: codec,
            channels: channels,
            displayTitle: displayTitle ?? title ?? (codec ?? "Audio"),
            spatialFormat: (audioSpatialFormat?.lowercased() == "none" ? nil : audioSpatialFormat),
            isDefault: isDefault ?? false
        )
    }

    func toSubtitle() -> SubtitleTrackDescriptor { makeSubtitle(server: nil) }

    func toSubtitle(server: Server) -> SubtitleTrackDescriptor { makeSubtitle(server: server) }

    fileprivate func makeSubtitle(server: Server?) -> SubtitleTrackDescriptor {
        SubtitleTrackDescriptor(
            id: index ?? 0,
            language: language,
            codec: codec,
            isForced: isForced ?? false,
            isImageBased: !(isTextSubtitleStream ?? true),
            displayTitle: displayTitle ?? title ?? language ?? (codec ?? "Subtitle"),
            isDefault: isDefault ?? false,
            deliveryURL: server.flatMap { server in
                guard let deliveryUrl, !deliveryUrl.isEmpty else { return nil }
                return try? ServerRelativeURL.resolve(deliveryUrl, against: server.url)
            }
        )
    }
}
