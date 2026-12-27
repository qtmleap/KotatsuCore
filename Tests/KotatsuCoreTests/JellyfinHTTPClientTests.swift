import Alamofire
import XCTest

@testable import KotatsuCore

final class JellyfinHTTPClientTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        @discardableResult func next() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
    }

    private struct Payload: Decodable, Sendable { let n: Int }

    private func start(
        _ handler: @escaping @Sendable (ScriptedHTTPServer.Request) -> ScriptedHTTPServer.Response
    ) async throws -> (server: ScriptedHTTPServer, url: URL) {
        let server = try ScriptedHTTPServer(handler: handler)
        let port = try await server.start()
        addTeardownBlock { server.stop() }
        return (server, try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)")))
    }

    private func makeClient(_ url: URL, token: String? = "synthetic-token") -> JellyfinHTTPClient {
        JellyfinHTTPClient(
            server: Server(id: "s", name: "s", url: url), accessToken: token, userId: "user",
            deviceId: "device")
    }

    // MARK: - Discovery

    /// The response is held far longer than the assertion allows, so only a
    /// propagated cancellation can end the call in time.
    func testDiscoverCancelsInFlightRequest() async throws {
        let (server, url) = try await start { _ in ScriptedHTTPServer.Response(delay: 60) }
        let task = Task { try await JellyfinHTTPClient.discover(url: url) }
        for _ in 0..<500 where server.requests.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(server.requests.count, 1, "request must be in flight before cancelling")

        let started = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("discover must throw when cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
    }

    func testDiscoverDecodesAndMapsFailures() async throws {
        let (_, url) = try await start { request in
            request.path.hasPrefix("/ok/")
                ? .json(["ServerName": "Home", "Id": "abc", "Version": "10.10.0"])
                : .json([String: String](), status: 404)
        }
        let info = try await JellyfinHTTPClient.discover(url: url.appendingPathComponent("ok"))
        XCTAssertEqual(info.toDomain(serverURL: url).name, "Home")
        do {
            _ = try await JellyfinHTTPClient.discover(url: url)
            XCTFail("404 must throw")
        } catch JellyfinAPIError.notFound {}
    }

    func testDiscoverRefusesACrossOriginRedirect() async throws {
        let (other, otherURL) = try await start { _ in .json(["ServerName": "Other", "Id": "o"]) }
        let (server, url) = try await start { _ in
            .redirect(to: otherURL.absoluteString + "/System/Info/Public")
        }
        do {
            _ = try await JellyfinHTTPClient.discover(url: url)
            XCTFail("a refused redirect must not look like success")
        } catch JellyfinAPIError.server(let status, _) {
            XCTAssertEqual(status, 302)
        }
        XCTAssertEqual(server.requests.map(\.path), ["/System/Info/Public"])
        XCTAssertTrue(other.requests.isEmpty)
    }

    // MARK: - 401

    private func fail401(_ client: JellyfinHTTPClient) async throws {
        do {
            _ = try await client.requestData(.get, path: "/System/Info")
            XCTFail("401 must throw")
        } catch JellyfinAPIError.unauthorized {}
    }

    /// Alamofire consults the retrier before finishing the request, so the
    /// callback has already run (or not) once the call throws.
    func test401FiresOnUnauthorizedOnlyWhenTheRequestCarriedAToken() async throws {
        let (server, url) = try await start { _ in .json([String: String](), status: 401) }
        for (token, expected) in [("synthetic-token", 1), (nil, 0), ("", 0)] as [(String?, Int)] {
            let fired = Counter()
            let client = makeClient(url, token: token)
            client.setOnUnauthorized { fired.next() }
            try await fail401(client)
            XCTAssertEqual(fired.count, expected, "token: \(token ?? "nil")")
        }
        XCTAssertEqual(
            server.requests.map { $0.headers["x-emby-token"] }, ["synthetic-token", nil, nil])
    }

    /// One failure is reported once, but it must not silence the next one.
    func testConsecutive401sEachFireOnUnauthorizedOnce() async throws {
        let (server, url) = try await start { _ in .json([String: String](), status: 401) }
        let fired = Counter()
        let client = makeClient(url)
        client.setOnUnauthorized { fired.next() }
        try await fail401(client)
        XCTAssertEqual(fired.count, 1)
        try await fail401(client)
        XCTAssertEqual(fired.count, 2)
        XCTAssertEqual(server.requests.count, 2)
    }

    func testRecentIDsForgetsTheOldestBeyondItsCapacity() {
        var recent = RecentIDs(capacity: 64)
        let ids = (0..<65).map { _ in UUID() }
        for id in ids.prefix(64) { XCTAssertTrue(recent.insert(id)) }
        XCTAssertFalse(recent.insert(ids[0]), "still remembered at capacity")

        XCTAssertTrue(recent.insert(ids[64]))
        XCTAssertEqual(recent.ids, Array(ids.dropFirst()))
        XCTAssertFalse(recent.insert(ids[64]))
        XCTAssertTrue(recent.insert(ids[0]), "the oldest was evicted")
        XCTAssertEqual(recent.ids.count, 64)
    }

    func testOtherStatusesDoNotFireOnUnauthorized() async throws {
        let (_, url) = try await start { _ in .json([String: String](), status: 403) }
        let fired = Counter()
        let client = makeClient(url)
        client.setOnUnauthorized { fired.next() }
        _ = try? await client.requestData(.get, path: "/System/Info")
        XCTAssertEqual(fired.count, 0)
    }

    func testAuthServiceForwardsOnUnauthorizedToTheClient() async throws {
        let (_, url) = try await start { _ in .json([String: String](), status: 401) }
        let fired = Counter()
        let client = makeClient(url)
        let auth = JellyfinAuthService(http: client)
        await auth.setOnUnauthorized { fired.next() }
        try await fail401(client)
        XCTAssertEqual(fired.count, 1)

        await auth.setOnUnauthorized(nil)
        try await fail401(client)
        XCTAssertEqual(fired.count, 1, "a removed callback must not fire")
    }

    func testRealContainerWiresOnUnauthorized() async throws {
        let (_, url) = try await start { _ in .json([String: String](), status: 401) }
        let fired = Counter()
        let container = ServiceContainer.real(
            server: Server(id: "s", name: "s", url: url), accessToken: "synthetic-token",
            userId: "user", onUnauthorized: { fired.next() })
        _ = try? await container.auth.listServerUsers()
        XCTAssertEqual(fired.count, 1)
    }

    // MARK: - User agent and version

    func testUserAgentNamesThePlatformAndBundleVersion() async throws {
        let version =
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        try await assertSends(version: version) { self.makeClient($0) }
    }

    func testExplicitClientVersionIsSent() async throws {
        try await assertSends(version: "9.8.7") {
            JellyfinHTTPClient(
                server: Server(id: "s", name: "s", url: $0), accessToken: "synthetic-token",
                userId: "user", deviceId: "device", clientVersion: "9.8.7")
        }
    }

    private func assertSends(
        version: String, from makeClient: (URL) -> JellyfinHTTPClient,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let (server, url) = try await start { _ in .json(["n": 1]) }
        _ = try await makeClient(url).requestData(.get, path: "/x")
        #if os(tvOS)
            let expected = "jellyfin tvOS \(version)"
        #elseif os(iOS)
            let expected = "jellyfin iOS \(version)"
        #else
            let expected = "jellyfin \(version)"
        #endif
        let headers = try XCTUnwrap(server.requests.first).headers
        XCTAssertEqual(headers["user-agent"], expected, file: file, line: line)
        XCTAssertEqual(
            headers["authorization"]?.contains("Version=\"\(version)\""), true,
            file: file, line: line)
    }

    // MARK: - Empty responses

    func test204SatisfiesAnEmptyResponseRequest() async throws {
        let (server, url) = try await start { _ in
            ScriptedHTTPServer.Response(status: 204, body: Data())
        }
        let _: JFEmptyResponse = try await makeClient(url).send(SyncPlayLeaveRequest())
        XCTAssertEqual(server.requests.map(\.path), ["/SyncPlay/Leave"])
    }

    // MARK: - Cache

    func testClearCacheEvictsACachedResponse() async throws {
        let hits = Counter()
        let (_, url) = try await start { _ in
            var response = ScriptedHTTPServer.Response.json(["n": hits.next()])
            response.headers["Cache-Control"] = "max-age=3600"
            return response
        }
        let client = makeClient(url)
        func fetch() async throws -> Int {
            try await client.request(.get, path: "/cached", as: Payload.self).n
        }

        // URLSession may store the response just after delivering it, so allow
        // a few misses until a request is answered without reaching the server.
        var cached: Int?
        for _ in 0..<50 where cached == nil {
            let before = hits.count
            let value = try await fetch()
            if hits.count == before { cached = value }
        }
        let stale = try XCTUnwrap(cached, "response was never served from the cache")

        client.clearCache()
        let fresh = try await fetch()
        XCTAssertGreaterThan(fresh, stale)
        XCTAssertEqual(fresh, hits.count, "must come from the server after clearCache()")
    }

    private struct LiveRequest: JFRequest {
        typealias Response = Payload
        let method: HTTPMethod = .get
        let path = "/live"
    }

    private struct CacheableRequest: JFRequest {
        let method: HTTPMethod = .get
        let path = "/static"
        let cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy
    }

    func testRequestsIgnoreCachesUnlessTheyOptIn() throws {
        let client = makeClient(try XCTUnwrap(URL(string: "https://example.com")))
        for policy in [
            try client.makeURLRequest(for: LiveRequest()).cachePolicy,
            try client.makeURLRequest(for: SyncPlayListRequest()).cachePolicy,
        ] {
            XCTAssertEqual(policy, .reloadIgnoringLocalCacheData)
        }
        XCTAssertEqual(
            try client.makeURLRequest(for: CacheableRequest()).cachePolicy, .useProtocolCachePolicy)
    }

    /// The response is cacheable and stored, yet every send reaches the server.
    func testALiveRequestIsNeverAnsweredFromTheCache() async throws {
        let hits = Counter()
        let (_, url) = try await start { _ in
            var response = ScriptedHTTPServer.Response.json(["n": hits.next()])
            response.headers["Cache-Control"] = "max-age=3600"
            return response
        }
        let client = makeClient(url)
        for expected in 1...5 {
            let value = try await client.send(LiveRequest()).n
            XCTAssertEqual(value, expected)
        }
    }

    func testResponsesAreNeverCachedOnDisk() throws {
        let client = makeClient(try XCTUnwrap(URL(string: "https://example.com")))
        XCTAssertEqual(client.urlCache.diskCapacity, 0)
        XCTAssertGreaterThan(client.urlCache.memoryCapacity, 0)
    }
}
