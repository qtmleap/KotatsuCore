import XCTest

@testable import KotatsuCore

final class ServerURLNormalizerTests: XCTestCase {
    private func candidates(_ input: String) -> [String] {
        ServerURLNormalizer.candidateURLs(for: input).map(\.absoluteString)
    }

    // MARK: - Candidates

    func testLocalInputWithoutSchemeTriesHTTPSThenHTTP() {
        let expected = [
            "  nas.local\n": "nas.local",
            "nas:8096": "nas:8096",
            "192.168.1.4:8096/web/index.html": "192.168.1.4:8096",
            "nas:8096/web/index.html#/home.html": "nas:8096",
            "nas:8096/web/#/details?id=1": "nas:8096",
            "nas/jellyfin//": "nas/jellyfin",
            "100.64.0.1:8096": "100.64.0.1:8096",
            "[::1]:8096/web": "[::1]:8096",
        ]
        for (input, address) in expected {
            XCTAssertEqual(
                candidates(input), ["https://\(address)", "http://\(address)"], input)
        }
    }

    /// Neither the port nor a spelling of the address makes a public host local.
    func testPublicInputWithoutSchemeIsNeverTriedOverHTTP() {
        let expected = [
            "jellyfin.example.com": "jellyfin.example.com",
            "jellyfin.example.com:8096": "jellyfin.example.com:8096",
            "example.com/jellyfin/web/": "example.com/jellyfin",
            "example.com/webapp": "example.com/webapp",
            "nas.local.example.com": "nas.local.example.com",
            "8.8.8.8:8096": "8.8.8.8:8096",
            "134744072": "134744072",
            "[2001:db8::1]:8096": "[2001:db8::1]:8096",
        ]
        for (input, address) in expected {
            XCTAssertEqual(candidates(input), ["https://\(address)"], input)
            XCTAssertNil(ServerURLNormalizer.normalize(input, defaultScheme: "http"), input)
        }
    }

    func testExplicitSchemeIsNeverUpgradedOrDowngraded() {
        XCTAssertEqual(candidates("http://example.com:8096"), ["http://example.com:8096"])
        XCTAssertEqual(candidates("http://nas:8096/"), ["http://nas:8096"])
        XCTAssertEqual(candidates("HTTP://NAS.Local/JF/web"), ["http://nas.local/JF"])
        XCTAssertEqual(candidates("https://example.com"), ["https://example.com"])
    }

    func testRejectsWhatCannotBeAServer() {
        let invalid = [
            "", "   ", "\n", "my server", "http://my server", "a\tb", "ftp://nas", "file:///etc",
            "javascript:", "javascript:alert(1)", "javascript://nas", "mailto:a@b.c", "http://",
            "https:///web", "http:nas", "://nas", "nas:", "nas:0", "nas:99999", "nas:80a",
            "a..b", ".nas", "-nas", "%6eas", "::1", "user:secret@nas", "http://user@nas",
            "nas/../admin", "/web", "#", "?",
        ]
        for input in invalid {
            XCTAssertEqual(candidates(input), [], input)
            XCTAssertNil(ServerURLNormalizer.normalize(input), input)
        }
    }

    func testNormalizeUsesTheDefaultSchemeOnlyWhenNoneIsGiven() {
        func normalize(_ input: String, _ scheme: String) -> String? {
            ServerURLNormalizer.normalize(input, defaultScheme: scheme)?.absoluteString
        }
        XCTAssertEqual(
            ServerURLNormalizer.normalize("nas:8096")?.absoluteString, "https://nas:8096")
        XCTAssertEqual(normalize("nas:8096", "http"), "http://nas:8096")
        XCTAssertEqual(normalize("https://nas", "http"), "https://nas")
        XCTAssertEqual(normalize("http://example.com", "https"), "http://example.com")
        XCTAssertNil(normalize("nas", "ftp"))
    }

    // MARK: - Discovery

    func testDiscoveryFallsBackFromHTTPSToHTTP() async throws {
        let auth = ProbeAuth { url in
            guard url.scheme == "http" else {
                throw JellyfinAPIError.transport(underlying: "tls")
            }
        }
        let service: any AuthService = auth
        let server = try await service.discoverServer(input: "nas:8096/web/")
        XCTAssertEqual(server.url.absoluteString, "http://nas:8096")
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://nas:8096", "http://nas:8096"])
    }

    func testDiscoveryOfAPublicHostNeverFallsBackToHTTP() async {
        let auth = ProbeAuth { url in
            if url.scheme == "https" { throw JellyfinAPIError.transport(underlying: "tls") }
        }
        await assertThrows(auth, "jellyfin.example.com:8096") {
            guard case JellyfinAPIError.transport = $0 else { return false }
            return true
        }
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://jellyfin.example.com:8096"])
    }

    func testDiscoveryStopsAtTheFirstAnswer() async throws {
        let auth = ProbeAuth { _ in }
        let server = try await auth.discoverServer(input: "nas")
        XCTAssertEqual(server.url.absoluteString, "https://nas")
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://nas"])
    }

    func testDiscoveryThrowsTheLastError() async {
        let auth = ProbeAuth { url in
            throw url.scheme == "https" ? JellyfinAPIError.forbidden : JellyfinAPIError.notFound
        }
        await assertThrows(auth, "nas") {
            guard case JellyfinAPIError.notFound = $0 else { return false }
            return true
        }
    }

    func testExplicitHTTPSFailureNeverFallsBackToHTTP() async {
        let auth = ProbeAuth { _ in throw JellyfinAPIError.transport(underlying: "tls") }
        await assertThrows(auth, "https://nas") { $0 is JellyfinAPIError }
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://nas"])
    }

    func testInvalidInputThrowsWithoutProbing() async {
        let auth = ProbeAuth { _ in }
        await assertThrows(auth, "ftp://nas") {
            guard case JellyfinAPIError.invalidURL = $0 else { return false }
            return true
        }
        let probed = await auth.probed
        XCTAssertEqual(probed, [])
    }

    func testCancellationErrorIsNotRetriedOverHTTP() async {
        let auth = ProbeAuth { _ in throw CancellationError() }
        await assertThrows(auth, "nas") { $0 is CancellationError }
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://nas"])
    }

    /// Some conformers surface a cancelled request as a transport error.
    func testCancelledTaskDoesNotProbeTheFallback() async {
        let auth = ProbeAuth { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw JellyfinAPIError.transport(underlying: "cancelled")
        }
        let result = await Task { try await auth.discoverServer(input: "nas") }.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://nas"])
    }

    private func assertThrows(
        _ auth: ProbeAuth, _ input: String, file: StaticString = #filePath, line: UInt = #line,
        _ matches: (any Error) -> Bool
    ) async {
        do {
            let server = try await auth.discoverServer(input: input)
            XCTFail("Unexpected server \(server.url)", file: file, line: line)
        } catch {
            XCTAssertTrue(matches(error), "Unexpected \(error)", file: file, line: line)
        }
    }
}

/// Records which URLs were probed; `probe` throws to make one fail.
private actor ProbeAuth: AuthService {
    private(set) var probed: [String] = []
    private let probe: @Sendable (URL) throws -> Void

    init(probe: @escaping @Sendable (URL) throws -> Void) { self.probe = probe }

    func discoverServer(url: URL) async throws -> Server {
        probed.append(url.absoluteString)
        try probe(url)
        return Server(id: "s", name: "s", url: url)
    }

    func authenticate(
        server: Server, username: String, password: String
    ) async throws -> (user: UserProfile, accessToken: String) { throw JellyfinAPIError.notFound }
    func initiateQuickConnect(server: Server) async throws -> QuickConnectSession {
        throw JellyfinAPIError.notFound
    }
    func pollQuickConnect(
        server: Server, session: QuickConnectSession
    ) async throws -> QuickConnectStatus { throw JellyfinAPIError.notFound }
    func storedUsers() async -> [StoredUser] { [] }
    func currentUser() async -> StoredUser? { nil }
    func switchUser(id: String) async throws {}
    func signOut(userId: String) async throws {}
    func addUser(_ user: UserProfile, server: Server, accessToken: String) async throws {}
    func accessToken(for userId: String) async -> String? { nil }
    func listServerUsers() async throws -> [UserProfile] { [] }
}
