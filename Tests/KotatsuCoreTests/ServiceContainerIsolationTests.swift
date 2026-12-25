import XCTest

@testable import KotatsuCore

/// The services of a container keep the account they were made for, whatever its
/// `auth` selects or removes afterwards.
final class ServiceContainerIsolationTests: XCTestCase {
    private static let session = PlaybackSession(
        id: "play", itemId: "item", mediaSourceId: "source",
        streamURL: URL(fileURLWithPath: "/dev/null"), isTranscoded: false, audioTracks: [],
        subtitleTracks: [], playSessionId: "play")

    func testReportsKeepTheirAccountAfterSelectingAnother() async throws {
        let f = try await makeFixture()
        try await f.container.auth.switchUser(f.b)
        try await assertStillSendsAsA(f)
        try await f.container.auth.switchUser(f.a)
        try await f.container.auth.switchUser(f.b)
        try await assertStillSendsAsA(f)
    }

    func testReportsKeepTheirAccountAfterAnotherSignedIn() async throws {
        let f = try await makeFixture()
        let c = UserProfile(id: "user-c", name: "C", serverId: "b")
        try await f.container.auth.addUser(c, server: f.b.server, accessToken: "token-c")
        try await assertStillSendsAsA(f)
    }

    func testReportsKeepTheirAccountAfterItSignedOut() async throws {
        let f = try await makeFixture()
        try await f.container.auth.signOut(f.a)
        try await assertStillSendsAsA(f)
    }

    /// The next container is the one that belongs to the new account.
    func testBothContainersReportAsTheirOwnAccount() async throws {
        let f = try await makeFixture()
        try await f.container.auth.switchUser(f.b)
        let next = ServiceContainer.real(
            server: f.b.server, accessToken: "token-b", userId: f.b.id,
            makeAuth: { _ in f.container.auth })
        await next.playback.reportStopped(
            session: Self.session, positionSeconds: 1, failed: false)
        XCTAssertEqual(
            sent(f.serverB, "/Sessions/Playing"), ["/Sessions/Playing/Stopped token-b"])
        try await assertStillSendsAsA(f, serverBReports: 1)
    }

    /// `auth` itself follows its selection.
    func testAuthUsesTheSelectedAccount() async throws {
        let f = try await makeFixture()
        try await f.container.auth.switchUser(f.b)
        _ = try await f.container.auth.listServerUsers()
        XCTAssertTrue(sent(f.serverB, "/Users").contains("/Users token-b"))
        XCTAssertEqual(sent(f.serverA, "/Users"), ["/Users/user-a token-a"], "only the refresh")
    }

    func testARejectedReportStillFiresOnUnauthorized() async throws {
        let fired = expectation(description: "unauthorized")
        let f = try await makeFixture(status: 401) { fired.fulfill() }
        await f.container.playback.reportStopped(
            session: Self.session, positionSeconds: 1, failed: false)
        await fulfillment(of: [fired], timeout: 10)
    }

    // MARK: - Helpers

    private struct Fixture {
        let serverA: ScriptedHTTPServer
        let serverB: ScriptedHTTPServer
        let a: StoredUser
        let b: StoredUser
        /// Built for account A. Both accounts are stored.
        let container: ServiceContainer
    }

    private func makeFixture(
        status: Int = 204, onUnauthorized: (@Sendable () -> Void)? = nil
    ) async throws -> Fixture {
        let suite = "app.jellyfin.tvos.tests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let (serverA, a) = try await makeAccount("a", status: status)
        let (serverB, b) = try await makeAccount("b", status: status)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(
            try JSONEncoder().encode([a, b]), forKey: JellyfinAuthService.storedUsersKey)
        let storage = FaultyStorage()
        storage.seed("token-a", "token:\(a.accountKey)")
        storage.seed("token-b", "token:\(b.accountKey)")
        var auth: JellyfinAuthService?
        let container = ServiceContainer.real(
            server: a.server, accessToken: "token-a", userId: a.id,
            onUnauthorized: onUnauthorized,
            makeAuth: { http in
                guard let own = UserDefaults(suiteName: suite) else {
                    preconditionFailure("no defaults for \(suite)")
                }
                let made = JellyfinAuthService(http: http, storage: storage, defaults: own)
                auth = made
                return made
            })
        try await container.auth.switchUser(a)
        await auth?.pendingProfileRefresh?.value
        return Fixture(serverA: serverA, serverB: serverB, a: a, b: b, container: container)
    }

    private func makeAccount(
        _ name: String, status: Int
    ) async throws -> (ScriptedHTTPServer, StoredUser) {
        let user: [String: String] = ["Id": "user-\(name)", "Name": name]
        let server = try ScriptedHTTPServer { request in
            switch request.path {
            case "/Users": .json([user])
            case "/Users/user-\(name)": .json(user)
            default: ScriptedHTTPServer.Response(status: status, body: Data())
            }
        }
        let port = try await server.start()
        addTeardownBlock { server.stop() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        return (
            server,
            StoredUser(
                profile: UserProfile(id: "user-\(name)", name: name, serverId: name),
                server: Server(id: name, name: name, url: url))
        )
    }

    private func assertStillSendsAsA(
        _ f: Fixture, serverBReports: Int = 0, line: UInt = #line
    ) async throws {
        let before = f.serverA.requests.count
        await f.container.playback.reportProgress(
            session: Self.session, positionSeconds: 1, isPaused: false)
        await f.container.playback.reportStopped(
            session: Self.session, positionSeconds: 2, failed: false)
        try await f.container.syncPlay.sendPause()
        _ = try? await f.container.media.fetchGenres(for: .movie)
        // Selecting A refreshes its profile in the background, at any moment.
        let requests = f.serverA.requests.dropFirst(before)
            .filter { $0.path != "/Users/user-a" }
        XCTAssertEqual(
            requests.prefix(3).map(\.path),
            ["/Sessions/Playing/Progress", "/Sessions/Playing/Stopped", "/SyncPlay/Pause"],
            line: line)
        XCTAssertEqual(requests.count, 4, "and the genres", line: line)
        for request in requests {
            XCTAssertEqual(request.headers["x-emby-token"], "token-a", request.path, line: line)
            XCTAssertEqual(
                request.headers["authorization"]?.contains("token-a"), true, request.path,
                line: line)
        }
        XCTAssertEqual(
            sent(f.serverB, "/Sessions/Playing").count, serverBReports, line: line)
        XCTAssertTrue(sent(f.serverB, "/SyncPlay").isEmpty, line: line)
    }

    private func sent(_ server: ScriptedHTTPServer, _ prefix: String) -> [String] {
        server.requests.filter { $0.path.hasPrefix(prefix) }
            .map { "\($0.path) \($0.headers["x-emby-token"] ?? "-")" }
    }
}
