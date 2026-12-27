import Foundation

/// Sort orders for full-library browsing. Raw values are Jellyfin's `SortBy`
/// wire names.
public enum LibrarySortOption: String, Sendable, Codable, Hashable, CaseIterable {
    case titleAscending = "SortName"
    case dateAddedDescending = "DateCreated"
    case releaseDateDescending = "PremiereDate"
    case ratingDescending = "CommunityRating"

    public var sortBy: String { rawValue }

    public var sortOrder: String {
        switch self {
        case .titleAscending: return "Ascending"
        case .dateAddedDescending, .releaseDateDescending, .ratingDescending: return "Descending"
        }
    }
}

/// One page request over every item of a kind.
public struct LibraryQuery: Sendable, Hashable {
    public var kind: MediaKind
    public var genre: String?
    public var sort: LibrarySortOption
    public var unplayedOnly: Bool
    public let favoritesOnly: Bool
    public var startIndex: Int
    public var limit: Int

    public init(
        kind: MediaKind,
        genre: String? = nil,
        sort: LibrarySortOption = .titleAscending,
        unplayedOnly: Bool = false,
        favoritesOnly: Bool = false,
        startIndex: Int = 0,
        limit: Int = 40
    ) {
        self.kind = kind
        self.genre = genre
        self.sort = sort
        self.unplayedOnly = unplayedOnly
        self.favoritesOnly = favoritesOnly
        self.startIndex = startIndex
        self.limit = limit
    }
}

public struct LibraryPage: Sendable, Hashable {
    public let items: [MediaItem]
    /// Every item matching the query, not only the ones on this page.
    public let totalCount: Int
    public let startIndex: Int

    public init(items: [MediaItem], totalCount: Int, startIndex: Int) {
        self.items = items
        self.totalCount = totalCount
        self.startIndex = startIndex
    }

    public var hasMore: Bool { startIndex + items.count < totalCount }
    public var nextStartIndex: Int { startIndex + items.count }
}

extension LibraryPage {
    /// Answers `query` from an in-memory pool the way the server would. The
    /// pool must be ordered newest-added first: `MediaItem` carries no
    /// creation date, so `.dateAddedDescending` keeps the pool's order.
    init(pool: [MediaItem], query: LibraryQuery) {
        let matching = pool.filter { item in
            item.kind == query.kind
                && (query.genre.map(item.genres.contains) ?? true)
                && !(query.unplayedOnly && item.isWatched)
                && (!query.favoritesOnly || item.isFavorite)
        }
        let sorted: [MediaItem]
        switch query.sort {
        case .titleAscending:
            sorted = matching.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .dateAddedDescending:
            sorted = matching
        case .releaseDateDescending:
            sorted = matching.sorted { ($0.year ?? .min) > ($1.year ?? .min) }
        case .ratingDescending:
            sorted = matching.sorted {
                ($0.communityRating ?? -1) > ($1.communityRating ?? -1)
            }
        }
        let start = max(0, query.startIndex)
        self.init(
            items: Array(sorted.dropFirst(start).prefix(max(0, query.limit))),
            totalCount: sorted.count,
            startIndex: start
        )
    }
}
