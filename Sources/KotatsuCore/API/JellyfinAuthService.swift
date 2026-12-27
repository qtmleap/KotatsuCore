import Foundation
import JellyfinSDK

/// Real `AuthService` implementation backed by a `JellyfinHTTPClient` for
/// the active session, plus a Keychain-backed store of previously
/// signed-in users so we can present a Netflix-style profile picker.
///
/// Selecting or removing an account retargets that client. Do not share it with
/// services that must stay with one account; `ServiceContainer` gives this one its
/// own.
public actor JellyfinAuthService: AuthService {
    private let http: JellyfinHTTPClient
    private let store: JellyfinAccountStore

    /// Called when the server answers a request that carried a token with 401.
    /// Consumers of the service can wire this to sign out or prompt for
    /// re-auth. Stored on the HTTP client, which is what detects the 401, so it
    /// covers only requests of services that share this one's client.
    public var onUnauthorized: (@Sendable () -> Void)? {
        get { http.onUnauthorized }
        set { http.setOnUnauthorized(newValue) }
    }

    public func setOnUnauthorized(_ callback: (@Sendable () -> Void)?) {
        http.setOnUnauthorized(callback)
    }

    // Storage keys — kept as constants for reuse in tests.
    static let currentUserKey = JellyfinAccountStore.currentUserKey
    static let currentAccountKey = JellyfinAccountStore.currentAccountKey
    static let storedUsersKey = JellyfinAccountStore.storedUsersKey

    /// Bumped on every selection change; background profile refreshes capture
    /// it and drop their result when it no longer matches.
    private var selectionGeneration = 0
    private var refreshTask: Task<Void, Never>?

    public init(
        http: JellyfinHTTPClient,
        keychain: KeychainStore = KeychainStore(),
        defaults: UserDefaults = .standard
    ) {
        self.http = http
        self.store = JellyfinAccountStore(
            keychain: SecureKeychainSecretStore(
                service: keychain.service, accessibility: .afterFirstUnlock,
                accessGroup: keychain.accessGroup),
            defaults: defaults)
    }

    /// Storage-injecting initializer for fault-injection tests.
    init(http: JellyfinHTTPClient, storage: any JellyfinSecretStore, defaults: sending UserDefaults)
    {
        self.http = http
        self.store = JellyfinAccountStore(keychain: storage, defaults: defaults)
    }

    /// The in-flight profile refresh, so tests can await it instead of sleeping.
    var pendingProfileRefresh: Task<Void, Never>? { refreshTask }

    // MARK: - Requests outside the session

    /// Sign-in, discovery and account checks never touch the shared client: each
    /// uses a client of its own, so a token left by the previous session can
    /// neither be sent to the target server nor race with media requests while
    /// the shared client is retargeted.
    private func isolatedClient(
        _ server: Server, accessToken: String? = nil
    ) -> JellyfinClient {
        .isolated(server: server, accessToken: accessToken, deviceId: http.deviceId)
    }

    private func signInService(
        _ server: Server, transport: any JellyfinTransport = JellyfinClient.isolatedTransport
    ) -> JellyfinSDK.JellyfinAuthService {
        JellyfinSDK.JellyfinAuthService(
            client: isolatedClient(server), store: store.credentials, transport: transport)
    }

    // MARK: - Discovery

    /// Probes the typed URL within its own scope. A redirect that leaves the
    /// scheme/host/port/base path (for example http -> https) is refused with
    /// a clear failure rather than followed, because credentials would later
    /// be refused for that endpoint anyway; the caller should enter the
    /// canonical URL.
    public func discoverServer(url: URL) async throws -> Server {
        let client = isolatedClient(Server(id: "", name: "", url: url))
        return try await JellyfinAPIError.translating {
            try await client.send(PublicSystemInfoRequest())
        }.toDomain(serverURL: url)
    }

    // MARK: - Authentication

    public func authenticate(
        server: Server, username: String, password: String
    ) async throws -> (user: UserProfile, accessToken: String) {
        let recorder = ResponseRecorder()
        let service = signInService(server, transport: recorder)
        let session = try await JellyfinAPIError.translating {
            try await service.authenticate(
                serverURL: server.url, serverInfo: nil, username: username, password: password)
        }
        return (try signedInUser(recorder, server: server), session.accessToken)
    }

    /// The whole user of the sign-in response `recorder` saw last.
    private func signedInUser(
        _ recorder: ResponseRecorder, server: Server
    ) throws -> UserProfile {
        let result: AuthenticationResultDTO
        do {
            result = try JellyfinJSON.decoder.decode(
                AuthenticationResultDTO.self, from: recorder.body)
        } catch {
            throw JellyfinAPIError.decoding(underlying: AppLogger.errorKind(error))
        }
        guard let user = result.user else { throw JellyfinAPIError.missingField("User") }
        return user.toDomain(server: server)
    }

    // MARK: - Quick Connect

    public func initiateQuickConnect(server: Server) async throws -> QuickConnectSession {
        let service = signInService(server)
        let session = try await JellyfinAPIError.translating {
            try await service.initiateQuickConnect(serverURL: server.url)
        }
        return QuickConnectSession(
            code: session.code, secret: session.secret,
            // Jellyfin does not send an explicit expiry; documented default is 10 minutes.
            expiresAt: Date().addingTimeInterval(600))
    }

    /// Throws a `JellyfinAPIError` when the poll or the token exchange fails;
    /// callers retry only while its `isTransient` is true.
    public func pollQuickConnect(
        server: Server, session: QuickConnectSession
    ) async throws
        -> QuickConnectStatus
    {
        try Task.checkCancellation()
        guard Date() < session.expiresAt else { return .expired }
        let recorder = ResponseRecorder()
        let service = signInService(server, transport: recorder)
        let status = try await JellyfinAPIError.translating {
            try await service.pollQuickConnect(
                JellyfinSDK.QuickConnectSession(
                    secret: session.secret, code: session.code, serverURL: server.url),
                serverInfo: nil)
        }
        // The caller commits the account after validating its active sign-in flow,
        // just as with username/password authentication.
        try Task.checkCancellation()
        switch status {
        case .pending: return .pending
        case .expired: return .expired
        case .authenticated(let signedIn):
            return .authenticated(
                try signedInUser(recorder, server: server), accessToken: signedIn.accessToken)
        }
    }

    // MARK: - User store

    public func storedUsers() async -> [StoredUser] {
        store.users()
    }

    public func currentUser() async -> StoredUser? {
        store.currentAccount()
    }

    public func switchUser(id: String) async throws {
        guard let account = try store.uniqueAccount(rawId: id) else {
            throw JellyfinAPIError.notFound
        }
        try await switchUser(account)
    }

    public func switchUser(_ account: StoredUser) async throws {
        try Task.checkCancellation()
        guard let user = store.storedAccount(account) else {
            throw JellyfinAPIError.notFound
        }
        guard let token = store.token(for: user) else {
            throw JellyfinAPIError.unauthorized
        }
        try Task.checkCancellation()
        select(user, token: token)
        startProfileRefresh(for: user, token: token)
    }

    /// Applies an account to the shared client and the current pointers.
    private func select(_ user: StoredUser, token: String) {
        selectionGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        store.setCurrent(user)
        http.updateServer(user.server)
        http.updateCredentials(accessToken: token, userId: user.profile.id)
    }

    /// Refresh `/Users/{id}` from an immutable snapshot so a changed avatar /
    /// display name propagates into the stored user list. The write is dropped
    /// when the selection, account or token changed in the meantime.
    private func startProfileRefresh(for user: StoredUser, token: String) {
        let generation = selectionGeneration
        let client = isolatedClient(user.server, accessToken: token)
        refreshTask = Task { [weak self] in
            do {
                let dto = try await JellyfinAPIError.translating {
                    try await client.send(AccountProfileRequest(userId: user.profile.id))
                }
                try Task.checkCancellation()
                await self?.applyRefreshedProfile(
                    dto, for: user, token: token, generation: generation)
            } catch {
                AppLogger.warning(
                    "Failed to refresh user profile: \(AppLogger.errorKind(error))")
            }
        }
    }

    private func applyRefreshedProfile(
        _ dto: UserDTO, for user: StoredUser, token: String, generation: Int
    ) {
        guard !Task.isCancelled,
            generation == selectionGeneration,
            store.currentAccountKeyValue == user.accountKey,
            http.accessToken == token
        else { return }
        store.replaceProfile(dto.toDomain(server: user.server), forKey: user.accountKey)
    }

    public func signOut(userId: String) async throws {
        guard let account = try store.uniqueAccount(rawId: userId) else {
            // No readable account has this id: only drop a legacy token left
            // under it. At most one unreadable profile could own that token,
            // and it is the account this id asks to sign out.
            try store.deleteCredential(JellyfinAccountStore.legacyTokenKey(rawId: userId))
            return
        }
        try await signOut(account)
    }

    public func signOut(_ account: StoredUser) async throws {
        // Remove exactly this local account and token first, synchronously,
        // so a same-account sign-in added while the remote logout is in
        // flight can never be deleted by this call. A failure leaves the
        // account, the selection and the remote session as they were.
        let isCurrent = store.currentAccountKeyValue == account.accountKey
        let removed = try store.removeAccount(account)
        if isCurrent {
            store.clearCurrent()  // the SDK leaves a pointer to a missing row
            selectionGeneration += 1
            refreshTask?.cancel()
            refreshTask = nil
            http.updateCredentials(accessToken: nil, userId: nil)
        }
        // Best effort: revoke exactly the captured token on its own server.
        // Transport errors are ignored — the token is gone from this device.
        if let removed, let token = removed.token {
            await discardSession(server: removed.account.server, accessToken: token)
        }
    }

    public func accessToken(for userId: String) async -> String? {
        guard let account = try? store.uniqueAccount(rawId: userId) else { return nil }
        return store.token(for: account)
    }

    public func accessToken(for account: StoredUser) async -> String? {
        guard let stored = store.storedAccount(account) else { return nil }
        return store.token(for: stored)
    }

    public func listServerUsers() async throws -> [UserProfile] {
        let dtos = try await http.send(GetUsersRequest())
        let server = http.server
        return dtos.map { $0.toDomain(server: server) }
    }

    // MARK: - Anonymous directory & session checks

    public func listPublicUsers(server: Server) async throws -> [UserProfile] {
        let client = isolatedClient(server)
        return try await JellyfinAPIError.translating {
            try await client.send(PublicUsersRequest())
        }.map { $0.toDomain(server: server) }
    }

    /// Validates the stored token against `/Users/Me` and requires the
    /// response to be that exact user. A cancelled caller MUST discard the
    /// result: cancellation is reported as `.unreachable`, never as a verdict
    /// on the token (callers should check `Task.isCancelled` afterwards).
    public func validateStoredSession(for account: StoredUser) async -> StoredSessionStatus {
        guard let stored = store.storedAccount(account) else { return .unauthorized }
        switch await signInService(stored.server)
            .validateStoredSession(of: JellyfinAccount(stored))
        {
        case .valid: return .valid
        case .unauthorized: return .unauthorized
        case .forbidden: return .forbidden
        case .unreachable: return .unreachable
        }
    }

    public func discardSession(server: Server, accessToken: String) async {
        _ = try? await isolatedClient(server, accessToken: accessToken)
            .send(AccountLogoutRequest())
    }

    public func addUser(_ user: UserProfile, server: Server, accessToken: String) async throws {
        try Task.checkCancellation()
        let account = StoredUser(profile: user, server: server)
        // Throws, changing nothing, when the scoped write fails or when the
        // insertion could strand an unresolved legacy token.
        try store.addAccount(account, token: accessToken)
        select(account, token: accessToken)
    }
}
