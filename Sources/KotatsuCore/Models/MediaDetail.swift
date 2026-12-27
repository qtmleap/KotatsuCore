import Foundation

public struct MediaDetail: Sendable, Codable, Identifiable, Hashable {
    public let item: MediaItem
    public let overview: String?
    public let genres: [String]
    public let tagline: String?
    public let mediaSources: [MediaSourceInfo]
    /// Grand total of nested items — for a `Series` this is the total number
    /// of episodes across every season. Nil for movies / items where the
    /// server didn't return the field.
    public let episodeCount: Int?
    /// Cast and crew in the server's billing order, one entry per person.
    public let people: [MediaPerson]
    public let studios: [String]

    public var id: String { item.id }

    public init(
        item: MediaItem,
        overview: String? = nil,
        genres: [String] = [],
        tagline: String? = nil,
        mediaSources: [MediaSourceInfo] = [],
        episodeCount: Int? = nil,
        people: [MediaPerson] = [],
        studios: [String] = []
    ) {
        self.item = item
        self.overview = overview
        self.genres = genres
        self.tagline = tagline
        self.mediaSources = mediaSources
        self.episodeCount = episodeCount
        self.people = people
        self.studios = studios
    }

    /// Accepts details encoded before `people` and `studios` existed.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            item: try c.decode(MediaItem.self, forKey: .item),
            overview: try c.decodeIfPresent(String.self, forKey: .overview),
            genres: try c.decode([String].self, forKey: .genres),
            tagline: try c.decodeIfPresent(String.self, forKey: .tagline),
            mediaSources: try c.decode([MediaSourceInfo].self, forKey: .mediaSources),
            episodeCount: try c.decodeIfPresent(Int.self, forKey: .episodeCount),
            people: try c.decodeIfPresent([MediaPerson].self, forKey: .people) ?? [],
            studios: try c.decodeIfPresent([String].self, forKey: .studios) ?? []
        )
    }
}

public struct MediaPerson: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let name: String
    /// Character name for actors. Nil when the server sends none.
    public let role: String?
    /// Jellyfin's person kind (`"Actor"`, `"Director"`, `"Writer"`, ...).
    public let type: String?
    public let imageURL: URL?

    public init(
        id: String,
        name: String,
        role: String? = nil,
        type: String? = nil,
        imageURL: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.type = type
        self.imageURL = imageURL
    }
}

public struct MediaSourceInfo: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let container: String?
    public let videoCodec: String?
    public let videoProfile: String?
    public let width: Int?
    public let height: Int?
    public let videoBitrate: Int?
    public let audioTracks: [AudioTrackDescriptor]
    public let subtitleTracks: [SubtitleTrackDescriptor]

    // HDR / bit depth / colour lifted from the primary video stream. Kept on
    // MediaSourceInfo so UI doesn't have to reach into raw streams to draw
    // an HDR badge or a "1080p HEVC 10bit 24fps" summary.
    public let videoRange: String?
    public let videoRangeType: String?
    public let bitDepth: Int?
    public let colorSpace: String?
    public let pixelFormat: String?
    public let frameRate: Double?
    public let videoLevel: Double?
    /// Total file size in bytes for the on-disk media. Used for the compact
    /// "1.4 GB" / "800 MB" badge on episode rows so viewers can weigh
    /// bandwidth cost between multi-release editions.
    public let fileSize: Int64?

    public init(
        id: String,
        container: String? = nil,
        videoCodec: String? = nil,
        videoProfile: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        videoBitrate: Int? = nil,
        audioTracks: [AudioTrackDescriptor] = [],
        subtitleTracks: [SubtitleTrackDescriptor] = [],
        videoRange: String? = nil,
        videoRangeType: String? = nil,
        bitDepth: Int? = nil,
        colorSpace: String? = nil,
        pixelFormat: String? = nil,
        frameRate: Double? = nil,
        videoLevel: Double? = nil,
        fileSize: Int64? = nil
    ) {
        self.id = id
        self.container = container
        self.videoCodec = videoCodec
        self.videoProfile = videoProfile
        self.width = width
        self.height = height
        self.videoBitrate = videoBitrate
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.videoRange = videoRange
        self.videoRangeType = videoRangeType
        self.bitDepth = bitDepth
        self.colorSpace = colorSpace
        self.pixelFormat = pixelFormat
        self.frameRate = frameRate
        self.videoLevel = videoLevel
        self.fileSize = fileSize
    }

    /// True when the source needs HDR-capable playback (HDR10 / HLG / Dolby
    /// Vision / etc.). `SDR` and unknown fall to false so the UI only
    /// upgrades the badge when the server says so explicitly.
    public var isHDR: Bool {
        guard let vrt = videoRangeType?.uppercased() else { return false }
        return vrt != "SDR"
    }
}

public struct AudioTrackDescriptor: Sendable, Codable, Identifiable, Hashable {
    public let id: Int
    public let language: String?
    public let codec: String?
    public let channels: Int?
    public let displayTitle: String
    /// Spatial audio marker from Jellyfin. `nil` when the stream is plain
    /// stereo/5.1/etc.; non-nil values are `"DolbyAtmos"`, `"DTSX"`, etc.
    public let spatialFormat: String?
    /// The container's default-track flag.
    public let isDefault: Bool

    public init(
        id: Int,
        language: String? = nil,
        codec: String? = nil,
        channels: Int? = nil,
        displayTitle: String,
        spatialFormat: String? = nil,
        isDefault: Bool = false
    ) {
        self.id = id
        self.language = language
        self.codec = codec
        self.channels = channels
        self.displayTitle = displayTitle
        self.spatialFormat = spatialFormat
        self.isDefault = isDefault
    }

    /// Accepts tracks encoded before `isDefault` existed.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(Int.self, forKey: .id),
            language: try c.decodeIfPresent(String.self, forKey: .language),
            codec: try c.decodeIfPresent(String.self, forKey: .codec),
            channels: try c.decodeIfPresent(Int.self, forKey: .channels),
            displayTitle: try c.decode(String.self, forKey: .displayTitle),
            spatialFormat: try c.decodeIfPresent(String.self, forKey: .spatialFormat),
            isDefault: try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        )
    }
}

public struct SubtitleTrackDescriptor: Sendable, Codable, Identifiable, Hashable {
    public let id: Int
    public let language: String?
    public let codec: String?
    public let isForced: Bool
    public let isImageBased: Bool
    public let displayTitle: String
    /// The container's default-track flag.
    public let isDefault: Bool
    /// Where to load the track from when the server delivers it as a separate
    /// file. Carries the access token in its query, so never log it. Nil for
    /// tracks embedded in the stream.
    public let deliveryURL: URL?

    public init(
        id: Int,
        language: String? = nil,
        codec: String? = nil,
        isForced: Bool = false,
        isImageBased: Bool = false,
        displayTitle: String,
        isDefault: Bool = false,
        deliveryURL: URL? = nil
    ) {
        self.id = id
        self.language = language
        self.codec = codec
        self.isForced = isForced
        self.isImageBased = isImageBased
        self.displayTitle = displayTitle
        self.isDefault = isDefault
        self.deliveryURL = deliveryURL
    }

    /// Accepts tracks encoded before `isDefault` and `deliveryURL` existed.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(Int.self, forKey: .id),
            language: try c.decodeIfPresent(String.self, forKey: .language),
            codec: try c.decodeIfPresent(String.self, forKey: .codec),
            isForced: try c.decode(Bool.self, forKey: .isForced),
            isImageBased: try c.decode(Bool.self, forKey: .isImageBased),
            displayTitle: try c.decode(String.self, forKey: .displayTitle),
            isDefault: try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false,
            deliveryURL: try c.decodeIfPresent(URL.self, forKey: .deliveryURL)
        )
    }
}
