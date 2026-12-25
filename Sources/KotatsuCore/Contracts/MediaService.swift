import Foundation

public protocol MediaService: Sendable {
    func fetchHeroFeatured() async throws -> MediaItem?
    func fetchContinueWatching() async throws -> [MediaItem]
    func fetchNextUp() async throws -> [MediaItem]
    func fetchLatestMovies() async throws -> [MediaItem]
    func fetchLatestSeries() async throws -> [MediaItem]
    func fetchFavorites() async throws -> [MediaItem]
    func fetchRandomForRewatch() async throws -> [MediaItem]
    /// Random items with **no** played-state filter — useful for fresh
    /// accounts where Continue Watching / Rewatch shelves would be empty.
    func fetchRandomSuggestions() async throws -> [MediaItem]

    /// Genre names available under the given item type (Series / Movie).
    /// Ordering follows the server (SortName ASC).
    func fetchGenres(for kind: MediaKind) async throws -> [String]
    /// Items belonging to `genre`, restricted to `kind`. Bounded — used to
    /// populate one shelf row, not a full library grid.
    func fetchItems(inGenre genre: String, kind: MediaKind) async throws -> [MediaItem]

    /// One page of the whole library, sorted and filtered by the server.
    func fetchLibraryPage(_ query: LibraryQuery) async throws -> LibraryPage

    func fetchDetail(id: String) async throws -> MediaDetail
    func fetchSeasons(seriesId: String) async throws -> [Season]
    func fetchEpisodes(seasonId: String) async throws -> [Episode]
    func fetchNextEpisode(seriesId: String) async throws -> Episode?

    func search(query: String, kind: MediaKind?) async throws -> [MediaItem]

    func setFavorite(id: String, isFavorite: Bool) async throws
    func setWatched(id: String, isWatched: Bool) async throws
}

extension MediaService {
    /// Compatibility default for conformers without real paging: pages over
    /// the bounded shelf they do offer, so `totalCount` covers only that shelf.
    public func fetchLibraryPage(_ query: LibraryQuery) async throws -> LibraryPage {
        let pool: [MediaItem]
        if let genre = query.genre {
            pool = try await fetchItems(inGenre: genre, kind: query.kind)
        } else {
            switch query.kind {
            case .movie: pool = try await fetchLatestMovies()
            case .series: pool = try await fetchLatestSeries()
            case .episode: pool = []
            }
        }
        // The conformer already filtered by genre; its items need not repeat it.
        var local = query
        local.genre = nil
        return LibraryPage(pool: pool, query: local)
    }
}
