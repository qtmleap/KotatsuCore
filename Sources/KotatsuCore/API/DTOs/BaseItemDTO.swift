import Foundation

/// One JSON object type covers Movie / Series / Episode / Season in the
/// Jellyfin API. Optional fields let each concrete kind ignore what it
/// doesn't need.
public struct BaseItemDTO: Codable, Sendable, Hashable {
    public let id: String
    public let name: String?
    public let originalTitle: String?
    public let type: String?
    public let mediaType: String?
    public let productionYear: Int?
    public let runTimeTicks: Int64?
    public let officialRating: String?
    public let communityRating: Double?
    public let overview: String?
    /// Jellyfin returns a **plural** `Taglines: [String]` array — the legacy
    /// singular `Tagline` field does not exist in 10.x. Convenience accessor
    /// `tagline` returns the first element for the common "one tagline" case.
    public let taglines: [String]?
    public let genres: [String]?
    /// Server-side filesystem path — used to sniff distribution-source tags
    /// like `[AP]` (Prime Video), `[BD]` (Blu-ray) that live in the file
    /// name. Requires `Fields=Path` on the shelf request.
    public let path: String?
    public let userData: UserItemDataDTO?

    // Image tags — the key is the image kind ("Primary", "Backdrop", "Logo", "Thumb").
    public let imageTags: [String: String]?
    public let backdropImageTags: [String]?
    public let parentBackdropItemId: String?
    public let parentBackdropImageTags: [String]?
    /// Reference to the parent series's Primary (portrait poster) — set on
    /// episode payloads. Lets us render "series poster on a Continue Watching
    /// episode tile" without a second lookup.
    public let seriesPrimaryImageTag: String?
    /// Reference to the parent series's Logo — set on episode payloads. Used
    /// so an episode tile can display the series's title logo overlay.
    public let parentLogoItemId: String?
    public let parentLogoImageTag: String?
    public let seriesId: String?
    public let seriesName: String?
    public let seasonId: String?
    public let seasonName: String?
    public let indexNumber: Int?
    public let parentIndexNumber: Int?
    public let childCount: Int?
    /// Total nested item count for containers. On a `Series` this is the
    /// grand total of episodes across all seasons — `ChildCount` on the same
    /// object is only the number of *seasons*.
    public let recursiveItemCount: Int?

    public let mediaSources: [MediaSourceDTO]?
    /// Cast and crew. Requires `Fields=People`.
    public let people: [BaseItemPersonDTO]?
    /// Requires `Fields=Studios`.
    public let studios: [NameGuidPairDTO]?

    /// Nested `{mediaSourceId: {widthAsString: {tile grid metadata}}}`. Empty
    /// dict when the server hasn't generated trickplay for this item; nil
    /// when the request didn't include `Trickplay` in Fields.
    // Wire-format representation of `Trickplay: { {msid}: { {width}: {...} } }`.
    // Kept internal because the mapping type is internal — callers should go
    // through `preferredTrickplay()` and receive the domain model.
    let trickplay: [String: [String: TrickplayInfoDTO]]?

    private enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case originalTitle = "OriginalTitle"
        case type = "Type"
        case mediaType = "MediaType"
        case productionYear = "ProductionYear"
        case runTimeTicks = "RunTimeTicks"
        case officialRating = "OfficialRating"
        case communityRating = "CommunityRating"
        case overview = "Overview"
        case taglines = "Taglines"
        case genres = "Genres"
        case path = "Path"
        case userData = "UserData"
        case imageTags = "ImageTags"
        case backdropImageTags = "BackdropImageTags"
        case parentBackdropItemId = "ParentBackdropItemId"
        case parentBackdropImageTags = "ParentBackdropImageTags"
        case seriesPrimaryImageTag = "SeriesPrimaryImageTag"
        case parentLogoItemId = "ParentLogoItemId"
        case parentLogoImageTag = "ParentLogoImageTag"
        case seriesId = "SeriesId"
        case seriesName = "SeriesName"
        case seasonId = "SeasonId"
        case seasonName = "SeasonName"
        case indexNumber = "IndexNumber"
        case parentIndexNumber = "ParentIndexNumber"
        case childCount = "ChildCount"
        case recursiveItemCount = "RecursiveItemCount"
        case mediaSources = "MediaSources"
        case people = "People"
        case studios = "Studios"
        case trickplay = "Trickplay"
    }

    public var mediaKind: MediaKind? {
        switch type?.lowercased() {
        case "movie": return .movie
        case "series": return .series
        case "episode": return .episode
        default: return nil
        }
    }

    public var runtimeSeconds: Int? {
        guard let ticks = runTimeTicks else { return nil }
        return Int(ticks / 10_000_000)
    }
}

/// One entry of `People`. Every field is optional so that a single malformed
/// entry cannot fail the whole item.
public struct BaseItemPersonDTO: Codable, Sendable, Hashable {
    public let id: String?
    public let name: String?
    public let role: String?
    public let type: String?
    public let primaryImageTag: String?

    private enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case role = "Role"
        case type = "Type"
        case primaryImageTag = "PrimaryImageTag"
    }
}

/// `NameGuidPair`, used by `Studios`. Only the name is shown.
public struct NameGuidPairDTO: Codable, Sendable, Hashable {
    public let name: String?

    private enum CodingKeys: String, CodingKey {
        case name = "Name"
    }
}

public struct UserItemDataDTO: Codable, Sendable, Hashable {
    public let played: Bool?
    public let isFavorite: Bool?
    public let playCount: Int?
    public let playbackPositionTicks: Int64?
    public let playedPercentage: Double?

    private enum CodingKeys: String, CodingKey {
        case played = "Played"
        case isFavorite = "IsFavorite"
        case playCount = "PlayCount"
        case playbackPositionTicks = "PlaybackPositionTicks"
        case playedPercentage = "PlayedPercentage"
    }

    public var playedPercentageFraction: Double? {
        if let p = playedPercentage { return max(0, min(1, p / 100)) }
        return nil
    }

    /// Convert Jellyfin's tick-based position into seconds. Nil / zero maps
    /// to nil so the caller can treat "no saved position" identically.
    public var playbackPositionSeconds: TimeInterval? {
        guard let ticks = playbackPositionTicks, ticks > 0 else { return nil }
        return TimeInterval(ticks) / 10_000_000
    }
}

/// Standard `QueryResult<BaseItemDto>` wrapper used by most media list
/// endpoints (`/Users/{id}/Items`, `/Shows/NextUp`, etc.).
public struct BaseItemQueryResultDTO: Codable, Sendable {
    public let items: [BaseItemDTO]
    public let totalRecordCount: Int?
    public let startIndex: Int?

    private enum CodingKeys: String, CodingKey {
        case items = "Items"
        case totalRecordCount = "TotalRecordCount"
        case startIndex = "StartIndex"
    }
}

/// `GET /Search/Hints` returns hint objects, not full BaseItemDto. Enough
/// fields overlap that we can reduce to `MediaItem` for the UI.
public struct SearchHintResultDTO: Codable, Sendable {
    public let searchHints: [SearchHintDTO]
    public let totalRecordCount: Int?

    private enum CodingKeys: String, CodingKey {
        case searchHints = "SearchHints"
        case totalRecordCount = "TotalRecordCount"
    }
}

public struct SearchHintDTO: Codable, Sendable {
    public let itemId: String?
    public let id: String?
    public let name: String?
    public let type: String?
    public let productionYear: Int?
    public let runTimeTicks: Int64?
    public let primaryImageTag: String?

    private enum CodingKeys: String, CodingKey {
        case itemId = "ItemId"
        case id = "Id"
        case name = "Name"
        case type = "Type"
        case productionYear = "ProductionYear"
        case runTimeTicks = "RunTimeTicks"
        case primaryImageTag = "PrimaryImageTag"
    }

    public func toMediaItem(server: Server) -> MediaItem? {
        let resolvedId = itemId ?? id
        guard let resolvedId else { return nil }
        let kind: MediaKind
        switch type?.lowercased() {
        case "movie": kind = .movie
        case "series": kind = .series
        case "episode": kind = .episode
        default: return nil
        }
        var poster: URL?
        if let tag = primaryImageTag, !tag.isEmpty,
            var comps = URLComponents(url: server.url, resolvingAgainstBaseURL: false)
        {
            var basePath = server.url.path
            if basePath.hasSuffix("/") { basePath.removeLast() }
            comps.path = basePath + "/Items/\(resolvedId)/Images/Primary"
            comps.queryItems = [
                URLQueryItem(name: "tag", value: tag),
                URLQueryItem(name: "quality", value: "90"),
                URLQueryItem(name: "maxWidth", value: "600"),
            ]
            poster = comps.url
        }
        return MediaItem(
            id: resolvedId,
            kind: kind,
            title: name ?? "Untitled",
            year: productionYear,
            runtimeSeconds: runTimeTicks.map { Int($0 / 10_000_000) },
            posterURL: poster
        )
    }
}
