import XCTest

@testable import KotatsuCore

final class LibraryFavoritesPaginationTests: XCTestCase {
    // MARK: - Request

    func testFiltersCombineUnplayedAndFavorite() throws {
        func filters(unplayed: Bool, favorites: Bool) throws -> String? {
            let request = LibraryPageRequest(
                userId: "u", includeItemTypes: "Movie",
                page: LibraryQuery(
                    kind: .movie, unplayedOnly: unplayed, favoritesOnly: favorites))
            let url = try request.buildURL(baseURL: XCTUnwrap(URL(string: "https://example.com")))
            return try Self.query(url.absoluteString)["Filters"]
        }
        XCTAssertEqual(try filters(unplayed: false, favorites: true), "IsFavorite")
        XCTAssertEqual(try filters(unplayed: true, favorites: true), "IsUnplayed,IsFavorite")
        XCTAssertEqual(try filters(unplayed: true, favorites: false), "IsUnplayed")
        XCTAssertNil(try filters(unplayed: false, favorites: false))
        XCTAssertFalse(LibraryQuery(kind: .movie).favoritesOnly)
    }

    // MARK: - Service

    /// 95 favorites of each kind: more than one 40-item page, and more than a
    /// 40-item limit shared by both kinds could ever return.
    func testServicePagesThroughEveryFavoriteOfOneKind() async throws {
        let total = 95
        let server = try ScriptedHTTPServer { request in
            let query = (try? Self.query(request.path)) ?? [:]
            guard query["Filters"] == "IsFavorite", let type = query["IncludeItemTypes"],
                let start = query["StartIndex"].flatMap(Int.init),
                let limit = query["Limit"].flatMap(Int.init)
            else { return .init(status: 400) }
            let ids = (start..<max(start, min(start + limit, total))).map { "\(type)-\($0)" }
            return .json([
                "Items": ids.map {
                    ["Id": $0, "Name": $0, "Type": type, "UserData": ["IsFavorite": true]]
                },
                "TotalRecordCount": total, "StartIndex": start,
            ])
        }
        let port = try await server.start()
        defer { server.stop() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let service: any MediaService = JellyfinMediaService(
            http: JellyfinHTTPClient(
                server: Server(id: "s", name: "s", url: url), accessToken: "token",
                userId: "user"))

        for (kind, type) in [(MediaKind.movie, "Movie"), (.series, "Series")] {
            let before = server.requests.count
            var items: [MediaItem] = []
            var page: LibraryPage
            repeat {
                page = try await service.fetchLibraryPage(
                    LibraryQuery(kind: kind, favoritesOnly: true, startIndex: items.count))
                XCTAssertEqual(page.totalCount, total)
                XCTAssertFalse(page.items.isEmpty)
                items += page.items
            } while page.hasMore && !page.items.isEmpty

            XCTAssertEqual(items.map(\.id), (0..<total).map { "\(type)-\($0)" })
            XCTAssertTrue(items.allSatisfy { $0.isFavorite && $0.kind == kind })
            let queries = try server.requests.dropFirst(before).map { try Self.query($0.path) }
            XCTAssertEqual(queries.map { $0["StartIndex"] }, ["0", "40", "80"])
            XCTAssertTrue(queries.allSatisfy { $0["IncludeItemTypes"] == type })
        }
    }

    // MARK: - Mock

    func testPoolFilterKeepsOnlyFavoritesAndCombinesWithUnplayed() {
        let pool = [
            MediaItem(id: "seen", kind: .movie, title: "A", isFavorite: true, isWatched: true),
            MediaItem(id: "plain", kind: .movie, title: "B"),
            MediaItem(id: "new", kind: .movie, title: "C", isFavorite: true),
            MediaItem(id: "show", kind: .series, title: "D", isFavorite: true),
        ]
        func ids(_ query: LibraryQuery) -> [String] {
            LibraryPage(pool: pool, query: query).items.map(\.id)
        }
        XCTAssertEqual(ids(LibraryQuery(kind: .movie, favoritesOnly: true)), ["seen", "new"])
        XCTAssertEqual(
            ids(LibraryQuery(kind: .movie, unplayedOnly: true, favoritesOnly: true)), ["new"])
        XCTAssertEqual(ids(LibraryQuery(kind: .movie)), ["seen", "plain", "new"])
    }

    func testMockServesItsSampleFavoritesPerKind() async throws {
        let mock: any MediaService = MockMediaService()
        let movies = try await mock.fetchLibraryPage(
            LibraryQuery(kind: .movie, favoritesOnly: true))
        XCTAssertEqual(Set(movies.items.map(\.id)), ["m-4", "m-6", "m-8"])
        XCTAssertEqual(movies.totalCount, 3)
        let series = try await mock.fetchLibraryPage(
            LibraryQuery(kind: .series, favoritesOnly: true))
        XCTAssertEqual(Set(series.items.map(\.id)), ["s-2", "s-5"])
    }

    // MARK: - Helpers

    private static func query(_ url: String) throws -> [String: String] {
        let items = try XCTUnwrap(URLComponents(string: url)).queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }
}
