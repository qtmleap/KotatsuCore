import CryptoKit
import Foundation
import XCTest

@testable import KotatsuCore

/// What releases before `JellyfinSDK` left on a device must still sign the user in.
final class SDKStorageCompatibilityTests: XCTestCase {
    private let suite = "app.jellyfin.tvos.tests.\(UUID().uuidString)"
    private lazy var keychain = KeychainStore(service: suite)

    override func tearDown() {
        keychain.removeEntireService()
        UserDefaults().removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeService(_ server: Server) throws -> JellyfinAuthService {
        let name = suite
        return JellyfinAuthService(
            http: JellyfinHTTPClient(server: server, deviceId: "compat-device"),
            keychain: keychain, defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
    }

    func testTheDefaultKeychainServiceIsUnchanged() {
        XCTAssertEqual(KeychainStore().service, "app.jellyfin.tvos.credentials")
        XCTAssertNil(KeychainStore().accessGroup)
    }

    /// The Keychain entry of a token is named after this hash.
    func testAccountKeysAreTheOnesAlreadyStored() throws {
        let endpoints = [
            "HTTPS://Media.Example.com:443/jf/": "https://media.example.com/jf",
            "http://192.168.1.4:8096": "http://192.168.1.4:8096",
            "http://host:80": "http://host",
            "https://user:pw@host/JF?x=1#f": "https://host/JF",
        ]
        for (url, endpoint) in endpoints {
            let user = StoredUser(
                profile: UserProfile(id: "raw", name: "", serverId: ""),
                server: Server(id: "", name: "", url: try XCTUnwrap(URL(string: url))))
            let expected = SHA256.hash(data: Data("\(endpoint)\nraw".utf8))
                .map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(user.accountKey, expected, url)
        }
    }

    /// Rows and tokens exactly as the previous release wrote them.
    func testAnExistingSignInIsRestoredWithoutChangingIt() async throws {
        let server = Server(
            id: "sid", name: "Home", url: try XCTUnwrap(URL(string: "http://127.0.0.1:1/jf")),
            version: "10.11")
        let user = StoredUser(
            profile: UserProfile(
                id: "raw", name: "Kid", serverId: "sid",
                primaryImageURL: URL(
                    string: "http://127.0.0.1:1/jf/Users/raw/Images/Primary?tag=t&quality=90"),
                hasParentalControls: true),
            server: server)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let rows = try JSONEncoder().encode([user])
        defaults.set(rows, forKey: "app.jellyfin.tvos.storedUsers")
        defaults.set(user.accountKey, forKey: "app.jellyfin.tvos.currentAccountKey")
        defaults.set("raw", forKey: "app.jellyfin.tvos.currentUserId")
        XCTAssertTrue(keychain.setString("token", forKey: "token:\(user.accountKey)"))

        let service = try makeService(server)
        let current = await service.currentUser()
        let token = await service.accessToken(for: user)

        XCTAssertEqual(current, user)
        XCTAssertEqual(token, "token")
        XCTAssertEqual(defaults.data(forKey: "app.jellyfin.tvos.storedUsers"), rows)
    }

    /// A row without the fields only Kotatsu requires is rebuilt from the SDK's account.
    func testAnIncompleteRowGetsTheCanonicalAvatarURL() async throws {
        let server = Server(
            id: "sid", name: "Home", url: try XCTUnwrap(URL(string: "http://127.0.0.1:1/jf")))
        let row: [String: Any] = [
            "profile": [
                "id": "raw", "name": "Kid",
                "primaryImageURL": "http://127.0.0.1:1/jf/Users/raw/Images/Primary?tag=t",
            ],
            "server": ["id": "sid", "name": "Home", "url": server.url.absoluteString],
        ]
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(
            try JSONSerialization.data(withJSONObject: [row]),
            forKey: "app.jellyfin.tvos.storedUsers")

        let users = try await makeService(server).storedUsers()

        let avatar = try XCTUnwrap(users.first?.profile.primaryImageURL)
        XCTAssertEqual(avatar.path, "/jf/UserImage")
        let items = try XCTUnwrap(
            URLComponents(url: avatar, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(
            Set(items),
            [
                URLQueryItem(name: "userId", value: "raw"), URLQueryItem(name: "tag", value: "t"),
                URLQueryItem(name: "quality", value: "90"),
            ])
    }

    /// The SDK's own session has no policy.
    func testSignInKeepsParentalControls() async throws {
        let loopback = try ScriptedHTTPServer { _ in
            ScriptedHTTPServer.Response(
                body: Data(
                    #"""
                    {"AccessToken":"t","ServerId":"s",
                     "User":{"Id":"u","Name":"U","Policy":{"MaxParentalRating":10}}}
                    """#.utf8))
        }
        addTeardownBlock { loopback.stop() }
        let port = try await loopback.start()
        let server = Server(
            id: "s", name: "S", url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)")))
        let service = try makeService(server)

        let result = try await service.authenticate(
            server: server, username: "u", password: "p")

        XCTAssertTrue(result.user.hasParentalControls)
        let sent = try XCTUnwrap(loopback.requests.first?.headers["authorization"])
        XCTAssertTrue(sent.contains(#"DeviceId="compat-device""#), sent)
        XCTAssertTrue(
            sent.contains(#"Client="\#(JellyfinCredentials.defaultClientName)""#), sent)
    }
}
