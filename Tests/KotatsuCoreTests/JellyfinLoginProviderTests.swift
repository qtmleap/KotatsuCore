import JellyfinSDK
import XCTest

@testable import KotatsuCore

final class JellyfinLoginProviderTests: XCTestCase {
    private typealias SDKError = JellyfinSDK.JellyfinAPIError
    private let info = PublicServerInfo(id: "sid", serverName: "Home", version: "10.11")

    // MARK: - Discovery

    func testLocalHostFallsBackToHTTPOnlyWhenHTTPSDoesNotAnswer() async throws {
        let auth = ScriptedAuth()
        await auth.failDiscovery { $0.scheme == "https" ? .transport(underlying: "x") : nil }
        let provider = JellyfinLoginProvider(auth: auth)
        XCTAssertFalse(provider.hasDiscoveredServer)

        let found = try await provider.discoverServer(rawInput: "nas:8096/web/")

        XCTAssertEqual(found.serverURL.absoluteString, "http://nas:8096")
        XCTAssertTrue(provider.hasDiscoveredServer)
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://nas:8096", "http://nas:8096"])
    }

    func testPublicHostIsNeverDowngraded() async {
        let auth = ScriptedAuth()
        await auth.failDiscovery { _ in .transport(underlying: "NSURLErrorDomain#-1001") }
        let provider = JellyfinLoginProvider(auth: auth)
        await assertThrows(SDKError.timeout) {
            _ = try await provider.discoverServer(rawInput: "jellyfin.example.com")
        }
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://jellyfin.example.com"])
        XCTAssertFalse(provider.hasDiscoveredServer)
    }

    func testAnAnswerWithAnErrorIsFinal() async {
        let auth = ScriptedAuth()
        await auth.failDiscovery { _ in .notFound }
        let provider = JellyfinLoginProvider(auth: auth)
        await assertThrows(SDKError.notFound) {
            _ = try await provider.discoverServer(rawInput: "nas")
        }
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://nas"])
    }

    /// A refused certificate may mean an interception; the other two are not the
    /// server's doing. None of them may lead to a plain `http` attempt.
    func testARefusedConnectionIsNeverDowngraded() async {
        let refusals: [SDKError] = [
            .untrustedCertificate, .insecureConnectionBlocked, .localNetworkDenied,
        ]
        for refusal in refusals {
            let auth = ScriptedAuth()
            await auth.failDiscovery { $0.scheme == "https" ? JellyfinAPIError(refusal) : nil }
            let provider = JellyfinLoginProvider(auth: auth)
            await assertThrows(refusal) {
                _ = try await provider.discoverServer(rawInput: "nas:8096")
            }
            let probed = await auth.probed
            XCTAssertEqual(probed, ["https://nas:8096"], "\(refusal)")
            XCTAssertFalse(provider.hasDiscoveredServer)
        }
    }

    /// `AuthService.discoverServer(input:)` is the other way in, and takes whatever
    /// error type a conformer throws. The refusal reaches the caller unchanged.
    func testDiscoveryByInputNeverDowngradesARefusedConnection() async {
        let sdk: [SDKError] = [
            .untrustedCertificate, .insecureConnectionBlocked, .localNetworkDenied,
        ]
        let system: [URLError.Code] = [
            .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
            .clientCertificateRejected, .clientCertificateRequired,
            .appTransportSecurityRequiresSecureConnection,
        ]
        var refusals: [any Error] = sdk
        refusals += sdk.map { KotatsuCore.JellyfinAPIError($0) }
        refusals += system.map { URLError($0) }
        for refusal in refusals {
            let expected = String(reflecting: refusal)
            let auth = ScriptedAuth()
            await auth.refuseHTTPSDiscovery(with: refusal)
            do {
                _ = try await auth.discoverServer(input: "nas")
                XCTFail("downgraded after \(expected)")
            } catch {
                XCTAssertEqual(String(reflecting: error), expected)
            }
            let probed = await auth.probed
            XCTAssertEqual(probed, ["https://nas"], expected)
        }
    }

    // MARK: - Signing in

    func testPasswordSignInKeepsTheWholeUserAndServer() async throws {
        let provider = JellyfinLoginProvider(auth: ScriptedAuth())
        let url = try XCTUnwrap(URL(string: "https://home.example/jf"))

        let session = try await provider.authenticate(
            serverURL: url, serverInfo: info, username: "u", password: "p")

        let signIn = try XCTUnwrap(provider.signIn(for: session))
        XCTAssertEqual(signIn.user, ScriptedAuth.user)
        XCTAssertEqual(
            signIn.server, Server(id: "sid", name: "Home", url: url, version: "10.11"))
        XCTAssertFalse(signIn.usedQuickConnect)
        XCTAssertEqual(
            session.account.accountKey,
            StoredUser(profile: signIn.user, server: signIn.server).accountKey)
        let other = AuthenticatedSession(account: session.account, accessToken: "other")
        XCTAssertNil(provider.signIn(for: other))
    }

    func testQuickConnectIsReportedAsSuchAndUsesTheOriginalSession() async throws {
        let auth = ScriptedAuth()
        let provider = JellyfinLoginProvider(auth: auth)
        let started = try await provider.initiateQuickConnect(
            serverURL: try XCTUnwrap(URL(string: "https://home.example")))
        XCTAssertEqual(started.code, "123456")

        guard
            case .authenticated(let session) = try await provider.pollQuickConnect(
                started, serverInfo: info)
        else { return XCTFail("expected a login") }

        XCTAssertEqual(provider.signIn(for: session)?.usedQuickConnect, true)
        let polled = await auth.polled
        XCTAssertEqual(polled, [ScriptedAuth.quickConnect])
    }

    func testRefusedQuickConnectMeansItIsTurnedOff() async throws {
        let auth = ScriptedAuth()
        await auth.failSignIn(.unauthorized)
        let provider = JellyfinLoginProvider(auth: auth)
        let url = try XCTUnwrap(URL(string: "https://home.example"))
        await assertThrows(SDKError.quickConnectDisabled) {
            _ = try await provider.initiateQuickConnect(serverURL: url)
        }
        await assertThrows(SDKError.unauthorized) {
            _ = try await provider.authenticate(
                serverURL: url, serverInfo: nil, username: "u", password: "p")
        }
    }

    // MARK: - Errors

    /// Callers tell offline and timeouts apart by the code in the text.
    func testConnectionFailuresSurviveTheRoundTrip() {
        let pairs: [(SDKError, String)] = [
            (.networkUnavailable, "NSURLErrorDomain#-1009"),
            (.timeout, "NSURLErrorDomain#-1001"),
            (.sslError, "NSURLErrorDomain#-1200"),
            (.untrustedCertificate, "NSURLErrorDomain#-1202"),
            (.insecureConnectionBlocked, "NSURLErrorDomain#-1022"),
            (.localNetworkDenied, "localNetworkDenied"),
            (.transportError(code: "NSURLErrorDomain#-1004"), "NSURLErrorDomain#-1004"),
        ]
        for (sdk, code) in pairs {
            let error = JellyfinAPIError(sdk)
            guard case .transport(let underlying) = error else {
                XCTFail("\(sdk) became \(error)")
                continue
            }
            XCTAssertEqual(underlying, code)
            XCTAssertTrue(error.isTransient)
            XCTAssertEqual(SDKError(error), sdk)
        }
    }

    /// `JellyfinHTTPClient` reports the code the system gave, not only -1202.
    func testEveryCertificateFailureIsAnUntrustedCertificate() {
        let codes: [URLError.Code] = [
            .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
            .clientCertificateRejected, .clientCertificateRequired,
        ]
        for code in codes {
            let error = JellyfinAPIError.transport(
                underlying: "\(NSURLErrorDomain)#\(code.rawValue)")
            XCTAssertEqual(SDKError(error), .untrustedCertificate, "\(code.rawValue)")
        }
    }

    /// The SDK names these two statuses; Kotatsu's callers tell them by number.
    func testNamedServerFailuresKeepTheirStatus() {
        let cases: [(SDKError, status: Int, isTransient: Bool)] = [
            (.serviceUnavailable(retryAfter: nil), 503, true),
            (.endpointObsolete, 410, false),
            (.httpError(statusCode: 500), 500, true),
        ]
        for (sdk, status, isTransient) in cases {
            let error = JellyfinAPIError(sdk)
            guard case .server(status, _) = error else {
                XCTFail("\(sdk) became \(error)")
                continue
            }
            XCTAssertEqual(error.isTransient, isTransient, "\(sdk)")
            XCTAssertEqual(SDKError(error), sdk)
        }
    }

    /// Only a server that did not answer at all may be tried over plain `http`.
    func testAServerThatIsStartingIsNotDowngraded() async {
        let auth = ScriptedAuth()
        await auth.failDiscovery { _ in
            JellyfinAPIError(SDKError.serviceUnavailable(retryAfter: 5))
        }
        let provider = JellyfinLoginProvider(auth: auth)
        await assertThrows(SDKError.serviceUnavailable(retryAfter: nil)) {
            _ = try await provider.discoverServer(rawInput: "nas")
        }
        let probed = await auth.probed
        XCTAssertEqual(probed, ["https://nas"])
    }

    private func assertThrows(
        _ expected: SDKError, line: UInt = #line, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? SDKError, expected, line: line)
        }
    }
}

private actor ScriptedAuth: AuthService {
    static let user = UserProfile(
        id: "u", name: "U", serverId: "sid", primaryImageURL: URL(string: "https://h/i?tag=1"),
        hasParentalControls: true)
    static let quickConnect = KotatsuCore.QuickConnectSession(
        code: "123456", secret: "s", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))

    private(set) var probed: [String] = []
    private(set) var polled: [KotatsuCore.QuickConnectSession] = []
    private var discoveryFailure: @Sendable (URL) -> KotatsuCore.JellyfinAPIError? = { _ in nil }
    private var httpsRefusal: (any Error)?
    private var signInFailure: KotatsuCore.JellyfinAPIError?

    func failDiscovery(_ failure: @escaping @Sendable (URL) -> KotatsuCore.JellyfinAPIError?) {
        discoveryFailure = failure
    }
    func refuseHTTPSDiscovery(with error: any Error) { httpsRefusal = error }
    func failSignIn(_ error: KotatsuCore.JellyfinAPIError) { signInFailure = error }

    func discoverServer(url: URL) async throws -> Server {
        probed.append(url.absoluteString)
        if url.scheme == "https", let httpsRefusal { throw httpsRefusal }
        if let error = discoveryFailure(url) { throw error }
        return Server(id: "sid", name: "Home", url: url)
    }
    func authenticate(
        server: Server, username: String, password: String
    ) async throws -> (user: UserProfile, accessToken: String) {
        if let signInFailure { throw signInFailure }
        return (Self.user, "token")
    }
    func initiateQuickConnect(
        server: Server
    ) async throws -> KotatsuCore.QuickConnectSession {
        if let signInFailure { throw signInFailure }
        return Self.quickConnect
    }
    func pollQuickConnect(
        server: Server, session: KotatsuCore.QuickConnectSession
    ) async throws -> QuickConnectStatus {
        polled.append(session)
        return .authenticated(Self.user, accessToken: "token")
    }
    func storedUsers() async -> [StoredUser] { [] }
    func currentUser() async -> StoredUser? { nil }
    func switchUser(id: String) async throws {}
    func signOut(userId: String) async throws {}
    func addUser(_ user: UserProfile, server: Server, accessToken: String) async throws {}
    func accessToken(for userId: String) async -> String? { nil }
    func listServerUsers() async throws -> [UserProfile] { [] }
}
