import XCTest

@testable import KotatsuCore

final class LibraryPageAndSortTests: XCTestCase {
    // MARK: - Requests

    func testLatestSeriesAsksForNewestFirst() throws {
        let query = try pairs(LatestSeriesQueryRequest(userId: "u"))
        XCTAssertEqual(query["SortBy"], "DateCreated")
        XCTAssertEqual(query["SortOrder"], "Descending")
        XCTAssertEqual(query["EnableTotalRecordCount"], "false")
        XCTAssertEqual(query["IncludeItemTypes"], "Series")
        XCTAssertEqual(query["Limit"], "15")
    }

    func testLibraryPageRequestSendsEveryOption() throws {
        let request = LibraryPageRequest(
            userId: "u", includeItemTypes: "Series",
            page: LibraryQuery(
                kind: .series, genre: "Sci-Fi & Fantasy", sort: .ratingDescending,
                unplayedOnly: true, startIndex: 80, limit: 25))
        XCTAssertEqual(request.path, "/Users/u/Items")
        XCTAssertEqual(request.method, .get)
        XCTAssertEqual(
            try pairs(request),
            [
                "IncludeItemTypes": "Series", "Recursive": "true", "StartIndex": "80",
                "Limit": "25", "SortBy": "CommunityRating", "SortOrder": "Descending",
                "Genres": "Sci-Fi & Fantasy", "Filters": "IsUnplayed",
                "EnableTotalRecordCount": "true", "Fields": baseListFields,
                "ImageTypeLimit": "1", "EnableImageTypes": "Primary,Backdrop,Logo",
            ])
    }

    func testDefaultQueryOmitsOptionalFilters() throws {
        let query = try pairs(
            LibraryPageRequest(
                userId: "u", includeItemTypes: "Movie", page: LibraryQuery(kind: .movie)))
        XCTAssertNil(query["Genres"])
        XCTAssertNil(query["Filters"])
        XCTAssertEqual(query["StartIndex"], "0")
        XCTAssertEqual(query["Limit"], "40")
        XCTAssertEqual(query["SortBy"], "SortName")
        XCTAssertEqual(query["SortOrder"], "Ascending")
    }

    func testSortOptionsMapToWireNames() {
        XCTAssertEqual(
            LibrarySortOption.allCases.map { "\($0.sortBy) \($0.sortOrder)" },
            [
                "SortName Ascending", "DateCreated Descending", "PremiereDate Descending",
                "CommunityRating Descending",
            ])
    }

    // MARK: - Page arithmetic

    func testPageBoundaries() {
        func page(_ count: Int, total: Int, start: Int) -> LibraryPage {
            let items = (0..<count).map { MediaItem(id: "\($0)", kind: .movie, title: "t") }
            return LibraryPage(items: items, totalCount: total, startIndex: start)
        }
        XCTAssertTrue(page(40, total: 81, start: 0).hasMore)
        XCTAssertEqual(page(40, total: 81, start: 40).nextStartIndex, 80)
        XCTAssertTrue(page(40, total: 81, start: 40).hasMore)
        XCTAssertFalse(page(40, total: 80, start: 40).hasMore)
        XCTAssertFalse(page(1, total: 81, start: 80).hasMore)
        XCTAssertFalse(page(0, total: 0, start: 0).hasMore)
    }

    // MARK: - Service

    func testServicePagesThroughTheLibrary() async throws {
        let server = try ScriptedHTTPServer { request in
            let start = request.path.contains("StartIndex=2") ? 2 : 0
            let ids = start == 0 ? ["a", "b"] : ["c"]
            return .json([
                "Items": ids.map { ["Id": $0, "Name": $0, "Type": "Movie"] },
                "TotalRecordCount": 3, "StartIndex": start,
            ])
        }
        let service = try await makeService(server)
        defer { server.stop() }

        let first = try await service.fetchLibraryPage(LibraryQuery(kind: .movie, limit: 2))
        XCTAssertEqual(first.items.map(\.id), ["a", "b"])
        XCTAssertEqual(first.totalCount, 3)
        XCTAssertTrue(first.hasMore)

        let second = try await service.fetchLibraryPage(
            LibraryQuery(kind: .movie, startIndex: first.nextStartIndex, limit: 2))
        XCTAssertEqual(second.items.map(\.id), ["c"])
        XCTAssertEqual(second.startIndex, 2)
        XCTAssertFalse(second.hasMore)

        XCTAssertEqual(server.requests.count, 2)
        XCTAssertTrue(
            server.requests.allSatisfy {
                $0.method == "GET" && $0.path.hasPrefix("/Users/user/Items?")
                    && $0.path.contains("IncludeItemTypes=Movie")
            })
    }

    func testMissingTotalEndsPagingInsteadOfLooping() async throws {
        let server = try ScriptedHTTPServer { _ in
            .json(["Items": [["Id": "a", "Type": "Series"]]])
        }
        let service = try await makeService(server)
        defer { server.stop() }
        let page = try await service.fetchLibraryPage(
            LibraryQuery(kind: .series, startIndex: 4, limit: 1))
        XCTAssertEqual(page.totalCount, 5)
        XCTAssertFalse(page.hasMore)
    }

    func testPageOffsetFollowsTheRequestNotTheEchoedIndex() async throws {
        let server = try ScriptedHTTPServer { _ in
            .json([
                "Items": [["Id": "a", "Type": "Movie"]], "TotalRecordCount": 10, "StartIndex": 0,
            ])
        }
        let service = try await makeService(server)
        defer { server.stop() }
        let page = try await service.fetchLibraryPage(
            LibraryQuery(kind: .movie, startIndex: 4, limit: 1))
        XCTAssertEqual(page.startIndex, 4)
        XCTAssertEqual(page.nextStartIndex, 5)
    }

    // MARK: - Mock and default

    func testMockSortsFiltersAndSlices() async throws {
        let mock: any MediaService = MockMediaService()
        let top = try await mock.fetchLibraryPage(
            LibraryQuery(kind: .movie, sort: .ratingDescending, limit: 3))
        XCTAssertEqual(top.items.map(\.id), ["m-4", "m-3", "m-8"])
        XCTAssertEqual(top.totalCount, SampleData.movies.count)

        let last = try await mock.fetchLibraryPage(
            LibraryQuery(kind: .movie, sort: .releaseDateDescending, startIndex: 9, limit: 3))
        XCTAssertEqual(last.items.map(\.id), ["m-10"])
        XCTAssertFalse(last.hasMore)

        let beyond = try await mock.fetchLibraryPage(LibraryQuery(kind: .series, startIndex: 99))
        XCTAssertTrue(beyond.items.isEmpty)
        XCTAssertFalse(beyond.hasMore)

        let none = try await mock.fetchLibraryPage(LibraryQuery(kind: .movie, genre: "no such"))
        XCTAssertEqual(none.totalCount, 0)
    }

    func testPoolFiltersPlayedItemsAndGenres() {
        let pool = [
            MediaItem(id: "seen", kind: .movie, title: "B", genres: ["X"], isWatched: true),
            MediaItem(id: "new", kind: .movie, title: "C", genres: ["X"]),
            MediaItem(id: "other", kind: .movie, title: "A", genres: ["Y"]),
            MediaItem(id: "show", kind: .series, title: "A", genres: ["X"]),
        ]
        func ids(_ query: LibraryQuery) -> [String] {
            LibraryPage(pool: pool, query: query).items.map(\.id)
        }
        XCTAssertEqual(ids(LibraryQuery(kind: .movie)), ["other", "seen", "new"])
        XCTAssertEqual(ids(LibraryQuery(kind: .movie, genre: "X", unplayedOnly: true)), ["new"])
        XCTAssertEqual(
            ids(LibraryQuery(kind: .movie, sort: .dateAddedDescending)), ["seen", "new", "other"])
    }

    // MARK: - Helpers

    private func pairs(_ request: some JFRequest) throws -> [String: String] {
        let url = try request.buildURL(baseURL: XCTUnwrap(URL(string: "https://example.com")))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func makeService(_ server: ScriptedHTTPServer) async throws -> any MediaService {
        let port = try await server.start()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        return JellyfinMediaService(
            http: JellyfinHTTPClient(
                server: Server(id: "s", name: "s", url: url), accessToken: "token",
                userId: "user"))
    }
}
