import Foundation
import JellyfinSDK
import os

/// Lets `JellyfinSDKUI.JellyfinLoginView` sign in through an `AuthService`.
///
/// The view's result has no room for everything Kotatsu stores about a user, nor
/// does it say how the user signed in, so both are kept here: pass the session the
/// view hands over to `signIn(for:)`. Use one provider per presented login flow.
public final class JellyfinLoginProvider: JellyfinAuthProvider {
    public struct SignIn: Sendable, Equatable {
        public let user: UserProfile
        public let server: Server
        public let usedQuickConnect: Bool
    }

    private struct State {
        /// By access token.
        var signIns: [String: SignIn] = [:]
        /// By secret. The SDK's session has no expiry date.
        var quickConnects: [String: QuickConnectSession] = [:]
        var hasDiscoveredServer = false
    }

    private let auth: any AuthService
    private let onServerDiscovered: (@Sendable () -> Void)?
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Parameter onServerDiscovered: Runs, on any thread, when the server step is done.
    public init(auth: any AuthService, onServerDiscovered: (@Sendable () -> Void)? = nil) {
        self.auth = auth
        self.onServerDiscovered = onServerDiscovered
    }

    /// The details of a login this provider returned.
    public func signIn(for session: AuthenticatedSession) -> SignIn? {
        state.withLock { $0.signIns[session.accessToken] }
    }

    /// Whether the user went through the server step. A flow that starts at a known
    /// server only does so after "Change Server".
    public var hasDiscoveredServer: Bool { state.withLock { $0.hasDiscoveredServer } }

    // MARK: - JellyfinAuthProvider

    /// Tries plain `http` only where the SDK does: for local hosts, after `https`
    /// did not answer. The login view shows the address it is about to use, and a
    /// public server must not be downgraded behind it. Nor may a refused certificate
    /// lead to `http`: somebody may be intercepting the connection.
    public func discoverServer(rawInput: String) async throws -> DiscoveredServer {
        var firstFailure: JellyfinAPIError?
        for url in try JellyfinServerURL.candidateURLs(for: rawInput) {
            try Task.checkCancellation()
            do {
                let server = try await auth.discoverServer(url: url)
                state.withLock { $0.hasDiscoveredServer = true }
                onServerDiscovered?()
                // Availability is not known here; a refusal hides the button.
                return DiscoveredServer(
                    serverURL: server.url, info: PublicServerInfo(server),
                    quickConnectEnabled: true)
            } catch let error as JellyfinAPIError {
                let failure = JellyfinSDK.JellyfinAPIError(error)
                guard case .transport = error, !JellyfinAPIError.forbidsAnotherAddress(error)
                else { throw failure }
                firstFailure = firstFailure ?? error
            }
        }
        throw JellyfinSDK.JellyfinAPIError(firstFailure ?? .invalidURL)
    }

    public func authenticate(
        serverURL: URL, serverInfo: PublicServerInfo?, username: String, password: String
    ) async throws -> AuthenticatedSession {
        let server = Server(url: serverURL, info: serverInfo)
        do {
            let result = try await auth.authenticate(
                server: server, username: username, password: password)
            return session(
                SignIn(user: result.user, server: server, usedQuickConnect: false),
                accessToken: result.accessToken, serverInfo: serverInfo)
        } catch let error as JellyfinAPIError {
            throw JellyfinSDK.JellyfinAPIError(error)
        }
    }

    public func initiateQuickConnect(
        serverURL: URL
    ) async throws -> JellyfinSDK.QuickConnectSession {
        do {
            let started = try await auth.initiateQuickConnect(
                server: Server(url: serverURL, info: nil))
            state.withLock { $0.quickConnects[started.secret] = started }
            return JellyfinSDK.QuickConnectSession(
                secret: started.secret, code: started.code, serverURL: serverURL)
        } catch let error as JellyfinAPIError {
            throw Self.quickConnectError(error)
        }
    }

    public func pollQuickConnect(
        _ session: JellyfinSDK.QuickConnectSession, serverInfo: PublicServerInfo?
    ) async throws -> QuickConnectPollStatus {
        guard let started = state.withLock({ $0.quickConnects[session.secret] }) else {
            return .expired
        }
        let server = Server(url: session.serverURL, info: serverInfo)
        do {
            switch try await auth.pollQuickConnect(server: server, session: started) {
            case .pending: return .pending
            case .expired: return .expired
            case .authenticated(let user, let accessToken):
                return .authenticated(
                    self.session(
                        SignIn(user: user, server: server, usedQuickConnect: true),
                        accessToken: accessToken, serverInfo: serverInfo))
            }
        } catch let error as JellyfinAPIError {
            throw Self.quickConnectError(error)
        }
    }

    // MARK: - Conversion

    private func session(
        _ signIn: SignIn, accessToken: String, serverInfo: PublicServerInfo?
    ) -> AuthenticatedSession {
        state.withLock { $0.signIns[accessToken] = signIn }
        return AuthenticatedSession(
            account: JellyfinAccount(StoredUser(profile: signIn.user, server: signIn.server)),
            accessToken: accessToken, serverInfo: serverInfo)
    }

    /// Jellyfin answers 401 while Quick Connect is turned off.
    private static func quickConnectError(
        _ error: JellyfinAPIError
    ) -> JellyfinSDK.JellyfinAPIError {
        if case .unauthorized = error { return .quickConnectDisabled }
        return JellyfinSDK.JellyfinAPIError(error)
    }
}

extension PublicServerInfo {
    public init(_ server: Server) {
        self.init(id: server.id, serverName: server.name, version: server.version)
    }
}

extension Server {
    fileprivate init(url: URL, info: PublicServerInfo?) {
        self.init(
            id: info?.id ?? "", name: info?.serverName ?? "", url: url, version: info?.version)
    }
}
