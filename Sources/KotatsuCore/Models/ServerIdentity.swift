import Foundation
import JellyfinSDK

/// Result of a short, uncached check of a stored account's access token.
public enum StoredSessionStatus: Sendable, Equatable {
    /// The server accepted the stored token.
    case valid
    /// The server rejected the token (401, or 404 for a deleted user), it belongs
    /// to another user, or no token is stored.
    case unauthorized
    /// The token is valid, but the server's policy refuses the user for now (403:
    /// parental schedule, no remote access). Keep the login.
    case forbidden
    /// The server could not be reached or answered with a non-auth failure.
    case unreachable
}

/// Failures raised by the local account store itself (not by the network).
public enum AccountStorageError: Error, Sendable, Equatable {
    /// The scoped Keychain item could not be written (or read back).
    case keychainWriteFailed
    /// A token could not be deleted from the Keychain. The account is still
    /// stored and usable, so removing it can be repeated.
    case keychainDeletionFailed
    /// A raw-user-id overload matched more than one stored account, counting
    /// those whose profile is unreadable.
    case ambiguousUserId(String)
}

// MARK: - Canonical endpoint identity

extension Server {
    /// Canonical credential namespace for this server: lowercase scheme and
    /// host, default port omitted, case-sensitive percent-encoded base path
    /// without trailing slash. Userinfo, query and fragment are dropped.
    public var connectionKey: String { ServerScope.connectionKey(for: url) }
}

extension StoredUser {
    /// Stable local identity: SHA-256 of the canonical endpoint, a delimiter
    /// and the raw Jellyfin user id. `id` stays the raw user id.
    public var accountKey: String {
        JellyfinAccount.accountKey(serverURL: server.url, userId: profile.id)
    }
}

// MARK: - Request scope

/// Scheme / host / effective port / base-path boundary that credentials may
/// be sent to.
typealias ServerScope = JellyfinSDK.ServerScope
