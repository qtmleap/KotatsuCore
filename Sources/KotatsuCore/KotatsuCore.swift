import Foundation

public struct ServiceContainer: Sendable {
    public let auth: any AuthService
    public let media: any MediaService
    public let playback: any PlaybackService
    public let syncPlay: any SyncPlayService
    public let system: any SystemService
    /// Set only for real backends; mocks have no HTTP cache.
    private var http: JellyfinHTTPClient?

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
        self.http = nil
    }

    /// Drops every API response cached by this container's HTTP client. Call
    /// when the signed-in account changes. No-op for mocks.
    public func clearHTTPCache() {
        http?.clearCache()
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
        let http = JellyfinHTTPClient(
            server: server,
            accessToken: accessToken,
            userId: userId
        )
        http.setOnUnauthorized(onUnauthorized)
        configureKingfisher(for: http)
        var container = ServiceContainer(
            auth: JellyfinAuthService(http: http),
            media: JellyfinMediaService(http: http),
            playback: JellyfinPlaybackService(
                http: http, deviceProfileBuilder: deviceProfileBuilder),
            syncPlay: JellyfinSyncPlayService(http: http),
            system: JellyfinSystemService(http: http)
        )
        container.http = http
        return container
    }

    /// Real backend for the sign-in flow, before we have a token. Only the
    /// `auth` service is usable until a user completes Quick Connect.
    public static func realDiscovery() -> ServiceContainer {
        let placeholderURL = URL(string: "about:blank") ?? URL(fileURLWithPath: "/")
        let placeholderServer = Server(id: "", name: "", url: placeholderURL)
        let http = JellyfinHTTPClient(server: placeholderServer)
        // No credentials yet — reset Kingfisher to anonymous mode so a stale
        // token from a previous session can't slip into fresh requests.
        JellyfinKingfisher.configure(auth: nil)
        var container = ServiceContainer(
            auth: JellyfinAuthService(http: http),
            media: JellyfinMediaService(http: http),
            playback: JellyfinPlaybackService(http: http),
            syncPlay: JellyfinSyncPlayService(http: http),
            system: JellyfinSystemService(http: http)
        )
        container.http = http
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
