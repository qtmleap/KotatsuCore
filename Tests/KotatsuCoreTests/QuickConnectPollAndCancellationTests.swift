import XCTest

@testable import KotatsuCore

final class QuickConnectPollAndCancellationTests: XCTestCase {

    private func makeServer(
        handler: @escaping @Sendable (ScriptedHTTPServer.Request) -> ScriptedHTTPServer.Response
    ) async throws -> (ScriptedHTTPServer, Server) {
        let loopback = try ScriptedHTTPServer(handler: handler)
        addTeardownBlock { loopback.stop() }
        let port = try await loopback.start()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        return (loopback, Server(id: "s", name: "Loopback", url: url))
    }

    private func makeService(server: Server) throws -> JellyfinAuthService {
        let suiteName = "app.jellyfin.tvos.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        return JellyfinAuthService(
            http: JellyfinHTTPClient(server: server, deviceId: "test-device"),
            keychain: KeychainStore(service: suiteName),
            defaults: defaults)
    }

    private func makeSession(expiresIn interval: TimeInterval) -> QuickConnectSession {
        QuickConnectSession(
            code: "123456", secret: "synthetic-secret",
            expiresAt: Date().addingTimeInterval(interval))
    }

    func testExpiredSessionReturnsExpiredWithoutTouchingTheNetwork() async throws {
        let (loopback, server) = try await makeServer { _ in .json(["Authenticated": true]) }
        let service = try makeService(server: server)

        let status = try await service.pollQuickConnect(
            server: server, session: makeSession(expiresIn: -1))

        XCTAssertEqual(status, .expired)
        XCTAssertTrue(loopback.requests.isEmpty)
    }

    func testUnknownSecretReturnsExpired() async throws {
        let (loopback, server) = try await makeServer { _ in .json([:], status: 404) }
        let service = try makeService(server: server)

        let status = try await service.pollQuickConnect(
            server: server, session: makeSession(expiresIn: 600))

        XCTAssertEqual(status, .expired)
        XCTAssertEqual(loopback.requests.count, 1)
    }

    func testOtherServerErrorsStillThrow() async throws {
        let (_, server) = try await makeServer { _ in .json([:], status: 500) }
        let service = try makeService(server: server)

        do {
            _ = try await service.pollQuickConnect(
                server: server, session: makeSession(expiresIn: 600))
            XCTFail("Expected a server error")
        } catch JellyfinAPIError.server(let status, _) {
            XCTAssertEqual(status, 500)
        }
    }

    // MARK: - Token exchange

    private static let exchangePath = "/Users/AuthenticateWithQuickConnect"

    /// Polls once against a server that has approved the code and answers the
    /// exchange with `exchange`. Fails unless the exchange was really reached.
    private func pollApprovedCode(
        exchange: ScriptedHTTPServer.Response, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> Result<QuickConnectStatus, any Error> {
        let (loopback, server) = try await makeServer { request in
            request.path.hasPrefix(Self.exchangePath)
                ? exchange
                : .json(["Authenticated": true, "Secret": "synthetic-secret", "Code": "123456"])
        }
        let service = try makeService(server: server)
        let result: Result<QuickConnectStatus, any Error>
        do {
            result = .success(
                try await service.pollQuickConnect(
                    server: server, session: makeSession(expiresIn: 600)))
        } catch {
            result = .failure(error)
        }
        XCTAssertEqual(loopback.requests.map(\.method), ["GET", "POST"], file: file, line: line)
        return result
    }

    func testExchangeSucceeds() async throws {
        let result = try await pollApprovedCode(
            exchange: .json(["AccessToken": "t", "User": ["Id": "u", "Name": "U"]]))

        guard case .authenticated(let user, let token) = try result.get() else {
            return XCTFail("Expected authentication, got \(result)")
        }
        XCTAssertEqual(user.id, "u")
        XCTAssertEqual(token, "t")
    }

    func testExchangeNotFoundReturnsExpired() async throws {
        let result = try await pollApprovedCode(exchange: .json([:], status: 404))

        XCTAssertEqual(try result.get(), .expired)
    }

    func testPermanentExchangeFailuresAreNotTransient() async throws {
        let responses: [ScriptedHTTPServer.Response] = [
            .json([:], status: 400), .json([:], status: 401), .json([:], status: 403),
            .json(["Unexpected": true]),  // undecodable
            .json(["AccessToken": "t"]),  // no user
            .redirect(to: "http://other.invalid/"),
        ]
        for response in responses {
            let result = try await pollApprovedCode(exchange: response)
            XCTAssertThrowsError(try result.get()) { error in
                XCTAssertEqual((error as? JellyfinAPIError)?.isTransient, false, "\(error)")
            }
        }
    }

    func testTemporaryExchangeFailuresAreTransient() async throws {
        for status in [408, 429, 500, 502, 503] {
            let result = try await pollApprovedCode(exchange: .json([:], status: status))
            XCTAssertThrowsError(try result.get()) { error in
                XCTAssertEqual((error as? JellyfinAPIError)?.isTransient, true, "\(error)")
            }
        }
        XCTAssertTrue(JellyfinAPIError.transport(underlying: "").isTransient)
    }

    func testCancellingAClientRequestCancelsItAndThrowsCancellationError() async throws {
        let (loopback, server) = try await makeServer { _ in
            ScriptedHTTPServer.Response(delay: 20)
        }
        let client = JellyfinHTTPClient(server: server, deviceId: "test-device")
        let task = Task { try await client.send(.get, path: "/Slow") }

        let deadline = Date().addingTimeInterval(5)
        while loopback.requests.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(loopback.requests.count, 1)
        let cancelledAt = Date()
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 5)
    }

    // MARK: - Cancelling a real poll

    /// The in-flight request answers after this long, successfully: ignoring
    /// the cancellation would go on to the exchange or return a session. It is
    /// below the 8 s request timeout so that timing out cannot pass either.
    private static let slowAnswer: TimeInterval = 6
    private static let promptly: TimeInterval = 2

    func testCancellingDuringThePollThrowsWithoutExchangingTheSecret() async throws {
        try await assertCancellingPoll(
            whileAnswering: "/QuickConnect/Connect",
            leavesOnly: ["GET /QuickConnect/Connect"])
    }

    func testCancellingDuringTheExchangeThrowsAndPersistsNothing() async throws {
        try await assertCancellingPoll(
            whileAnswering: Self.exchangePath,
            leavesOnly: ["GET /QuickConnect/Connect", "POST \(Self.exchangePath)"])
    }

    /// Runs `pollQuickConnect` against a server that approves the code but is
    /// slow to answer `slowPath`, and cancels once that request has arrived.
    private func assertCancellingPoll(
        whileAnswering slowPath: String, leavesOnly expectedRequests: [String],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let userId = "cancelled-user"
        let (loopback, server) = try await makeServer { request in
            var response: ScriptedHTTPServer.Response =
                request.path.hasPrefix(Self.exchangePath)
                ? .json(["AccessToken": "synthetic-token", "User": ["Id": userId, "Name": "U"]])
                : .json(["Authenticated": true, "Secret": "synthetic-secret", "Code": "123456"])
            if request.path.hasPrefix(slowPath) { response.delay = Self.slowAnswer }
            return response
        }
        let suiteName = "app.jellyfin.tvos.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let keychain = KeychainStore(service: suiteName)
        defer {
            keychain.removeEntireService()
            defaults.removePersistentDomain(forName: suiteName)
        }
        let http = JellyfinHTTPClient(server: server, deviceId: "test-device")
        let service = JellyfinAuthService(
            http: http, keychain: keychain,
            defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let session = makeSession(expiresIn: 600)
        // The query carries the secret; only method and path matter here.
        let received = {
            loopback.requests.map { "\($0.method) \($0.path.prefix { $0 != "?" })" }
        }

        let task = Task { try await service.pollQuickConnect(server: server, session: session) }
        let deadline = Date().addingTimeInterval(5)
        while received().count < expectedRequests.count, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(received(), expectedRequests, "before cancelling", file: file, line: line)

        let cancelledAt = Date()
        task.cancel()
        let result = await task.result
        XCTAssertLessThan(
            Date().timeIntervalSince(cancelledAt), Self.promptly, file: file, line: line)
        XCTAssertThrowsError(try result.get(), file: file, line: line) { error in
            XCTAssertTrue(
                error is CancellationError, "Expected CancellationError, got \(error)",
                file: file, line: line)
        }
        XCTAssertEqual(received(), expectedRequests, "after cancelling", file: file, line: line)

        let storedUsers = await service.storedUsers()
        let currentUser = await service.currentUser()
        let storedToken = await service.accessToken(for: userId)
        XCTAssertTrue(storedUsers.isEmpty, file: file, line: line)
        XCTAssertNil(currentUser, file: file, line: line)
        XCTAssertNil(storedToken, file: file, line: line)
        let account = StoredUser(
            profile: UserProfile(id: userId, name: "U", serverId: server.id), server: server)
        for key in [
            JellyfinAccountStore.tokenKey(account),
            JellyfinAccountStore.legacyTokenKey(rawId: userId),
        ] {
            XCTAssertNil(keychain.string(forKey: key), file: file, line: line)
        }
        for key in [
            JellyfinAuthService.storedUsersKey, JellyfinAuthService.currentUserKey,
            JellyfinAuthService.currentAccountKey,
        ] {
            XCTAssertNil(defaults.object(forKey: key), key, file: file, line: line)
        }
        XCTAssertNil(http.accessToken, file: file, line: line)
        XCTAssertNil(http.userId, file: file, line: line)
    }
}
