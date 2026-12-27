import Foundation

public struct ServiceContainer: Sendable {
    public let auth: any AuthService
    public let media: any MediaService
    public let playback: any PlaybackService
    public let syncPlay: any SyncPlayService
    public let system: any SystemService
    /// Empty for mocks, which have no HTTP cache.
    private var httpClients: [JellyfinHTTPClient] = []

    public init(
        auth: any AuthService,
        media: any MediaService,
        playback: any PlaybackService,
        syncPlay: any SyncPlayService,
        system: any SystemService
    ) {
        self.auth = auth
        self.media = media
        self.playback = playback
        self.syncPlay = syncPlay
        self.system = system
    }

    /// Drops every API response cached by this container's HTTP clients. Call
    /// when the signed-in account changes. No-op for mocks.
    public func clearHTTPCache() {
        for client in httpClients { client.clearCache() }
    }

    public static func mock() -> ServiceContainer {
        ServiceContainer(
            auth: MockAuthService(),
            media: MockMediaService(),
            playback: MockPlaybackService(),
            syncPlay: MockSyncPlayService(),
            system: MockSystemService()
        )
    }

    /// Real backend wired against a live Jellyfin server. The caller is
    /// expected to have already obtained an `accessToken` (via Quick Connect
    /// or by restoring a keychained user).
    ///
    /// `media`, `playback`, `syncPlay` and `system` belong to this account and
    /// server for as long as they exist. Selecting or removing an account through
    /// `auth` never changes what they send, so a late playback report is still made
    /// by the account that played; build a new container for the new account.
    ///
    /// As a side effect, applies the current auth context to Kingfisher's
    /// shared downloader so `/Users/{id}/Images/Primary` and friends are
    /// fetched with the same `Authorization` header as the API client.
    ///
    /// `onUnauthorized` runs, on an arbitrary queue, each time the server
    /// answers a request that carried a token with 401.
    public static func real(
        server: Server,
        accessToken: String,
        userId: String,
        deviceProfileBuilder: DeviceProfileBuilder = DeviceProfileBuilder(),
        onUnauthorized: (@Sendable () -> Void)? = nil
    ) -> ServiceContainer {
        real(
            server: server, accessToken: accessToken, userId: userId,
            deviceProfileBuilder: deviceProfileBuilder, onUnauthorized: onUnauthorized,
            makeAuth: { JellyfinAuthService(http: $0) })
    }

    /// `makeAuth` lets tests keep accounts out of the real keychain.
    static func real(
        server: Server,
        accessToken: String,
        userId: String,
        deviceProfileBuilder: DeviceProfileBuilder = DeviceProfileBuilder(),
        onUnauthorized: (@Sendable () -> Void)? = nil,
        makeAuth: (JellyfinHTTPClient) -> any AuthService
    ) -> ServiceContainer {
        func makeClient() -> JellyfinHTTPClient {
            let http = JellyfinHTTPClient(
                server: server, accessToken: accessToken, userId: userId)
            http.setOnUnauthorized(onUnauthorized)
            return http
        }
        let http = makeClient()
        configureKingfisher(for: http)
        return assemble(
            auth: makeAuth, authClient: makeClient(), accountClient: http,
            deviceProfileBuilder: deviceProfileBuilder)
    }

    /// Real backend for the sign-in flow, before we have a token. Only the
    /// `auth` service is usable until a user completes Quick Connect.
    public static func realDiscovery() -> ServiceContainer {
        let placeholderURL = URL(string: "about:blank") ?? URL(fileURLWithPath: "/")
        let placeholderServer = Server(id: "", name: "", url: placeholderURL)
        // No credentials yet — reset Kingfisher to anonymous mode so a stale
        // token from a previous session can't slip into fresh requests.
        JellyfinKingfisher.configure(auth: nil)
        return assemble(
            auth: { JellyfinAuthService(http: $0) },
            authClient: JellyfinHTTPClient(server: placeholderServer),
            accountClient: JellyfinHTTPClient(server: placeholderServer),
            deviceProfileBuilder: DeviceProfileBuilder())
    }

    /// `auth` retargets its client whenever an account is selected or removed, so it
    /// gets one of its own. Nothing outside the services holds `accountClient`, and
    /// none of them changes its credentials.
    private static func assemble(
        auth makeAuth: (JellyfinHTTPClient) -> any AuthService,
        authClient: JellyfinHTTPClient, accountClient: JellyfinHTTPClient,
        deviceProfileBuilder: DeviceProfileBuilder
    ) -> ServiceContainer {
        var container = ServiceContainer(
            auth: makeAuth(authClient),
            media: JellyfinMediaService(http: accountClient),
            playback: JellyfinPlaybackService(
                http: accountClient, deviceProfileBuilder: deviceProfileBuilder),
            syncPlay: JellyfinSyncPlayService(http: accountClient),
            system: JellyfinSystemService(http: accountClient)
        )
        container.httpClients = [authClient, accountClient]
        return container
    }

    private static func configureKingfisher(for http: JellyfinHTTPClient) {
        guard
            let auth = JellyfinImageAuth(
                serverURL: http.server.url, headerValue: http.authorizationHeaderValue)
        else {
            JellyfinKingfisher.configure(auth: nil)
            return
        }
        JellyfinKingfisher.configure(auth: auth)
    }
}
