import Foundation
import JellyfinSDK

/// Kotatsu's view of the accounts in a `JellyfinCredentialStore`.
///
/// The SDK owns the storage: tokens in the Keychain, legacy `token:<rawUserId>`
/// migration, and the quarantine for ambiguous tokens and unreadable profiles. It
/// does so in Kotatsu's own keys and format, so existing sign-ins stay valid.
///
/// The SDK's account has no parental-control flag, server version or exact
/// avatar URL, so whole `StoredUser`s are read from and written to the same rows.
/// Those read-modify-write sequences run under one process-wide recursive lock
/// because several auth actors may share the same defaults. The lock is never
/// held across an `await`.
struct JellyfinAccountStore {
    static let currentUserKey = "app.jellyfin.tvos.currentUserId"
    static let currentAccountKey = "app.jellyfin.tvos.currentAccountKey"
    static let storedUsersKey = "app.jellyfin.tvos.storedUsers"
    /// `[Data]`: stored profiles that could not be decoded.
    static let corruptUsersKey = "app.jellyfin.tvos.quarantinedStoredUsers"

    private static let lock = NSRecursiveLock()

    let credentials: JellyfinCredentialStore
    let defaults: UserDefaults
    private let secrets: any JellyfinSecretStore

    init(keychain: any JellyfinSecretStore, defaults: UserDefaults) {
        self.secrets = keychain
        self.defaults = defaults
        credentials = JellyfinCredentialStore(
            configuration: .kotatsu, secrets: keychain, defaults: defaults)
    }

    private func transaction<T>(_ body: () throws -> T) rethrows -> T {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return try body()
    }

    // MARK: Keys

    static func tokenKey(_ account: StoredUser) -> String { "token:\(account.accountKey)" }
    static func legacyTokenKey(rawId: String) -> String { "token:\(rawId)" }

    // MARK: Accounts

    func users() -> [StoredUser] {
        transaction { storedUsers(for: credentials.accounts()) }
    }

    func saveUsers(_ users: [StoredUser]) {
        if let data = try? JSONEncoder().encode(users) {
            defaults.set(data, forKey: Self.storedUsersKey)
        }
    }

    /// The stored row with this account key, if any.
    func storedAccount(_ account: StoredUser) -> StoredUser? {
        let key = account.accountKey
        return users().first { $0.accountKey == key }
    }

    /// The single stored account with this raw id; throws when several
    /// endpoints share it or an unreadable profile does, returns nil when no
    /// readable one does.
    func uniqueAccount(rawId: String) throws -> StoredUser? {
        try transaction {
            do {
                return try credentials.account(uniqueUserId: rawId).map(storedUser)
            } catch {
                throw AccountStorageError.ambiguousUserId(rawId)
            }
        }
    }

    /// Replaces the stored profile of exactly this account, if still stored.
    func replaceProfile(_ profile: UserProfile, forKey key: String) {
        transaction {
            var all = users()
            guard let idx = all.firstIndex(where: { $0.accountKey == key }) else { return }
            guard profile.id == all[idx].profile.id else { return }
            all[idx] = StoredUser(profile: profile, server: all[idx].server)
            saveUsers(all)
        }
    }

    /// Inserts or replaces the account together with its token. Nothing changes
    /// when the token cannot be written, or while an unresolved legacy token of a
    /// *different* account with the same raw id could be stranded by the new row.
    func addAccount(_ account: StoredUser, token: String) throws {
        try transaction {
            do {
                try credentials.save(JellyfinAccount(account), accessToken: token)
            } catch {
                throw AccountStorageError.keychainWriteFailed
            }
            // Completes the row the SDK wrote and makes it the most recent one.
            let key = account.accountKey
            saveUsers(users().filter { $0.accountKey != key } + [account])
        }
    }

    /// Removes exactly this account's row and token(s) and returns the token
    /// that was stored, so the caller can revoke it remotely afterwards. Also
    /// clears the current pointer when it names this account.
    ///
    /// Throws when the Keychain keeps a token. The row then stays, so that the
    /// credential is never orphaned and the account remains usable and removable.
    func removeAccount(_ account: StoredUser) throws -> (account: StoredUser, token: String?)? {
        try transaction {
            // Read without migrating: the SDK decides on the token in use and the
            // deletion order from one migration of its own.
            let key = account.accountKey
            let target = rows().first { $0.accountKey == key }
            do {
                let token = try credentials.remove(JellyfinAccount(target ?? account))
                return target.map { ($0, token) }
            } catch {
                throw AccountStorageError.keychainDeletionFailed
            }
        }
    }

    // MARK: Current pointer

    func currentAccount() -> StoredUser? {
        transaction { credentials.currentAccount().map(storedUser) }
    }

    var currentAccountKeyValue: String? {
        if let key = defaults.string(forKey: Self.currentAccountKey) { return key }
        return currentAccount()?.accountKey
    }

    func setCurrent(_ account: StoredUser) { credentials.setCurrent(JellyfinAccount(account)) }

    func clearCurrent() { credentials.clearCurrent() }

    // MARK: Tokens

    /// The token in use, or nil when there is none or it cannot be read.
    func token(for account: StoredUser) -> String? {
        try? credentials.accessToken(for: JellyfinAccount(account))
    }

    /// Deletes a Keychain item; one that does not exist counts as deleted.
    func deleteCredential(_ key: String) throws {
        do {
            try secrets.erase(key)
        } catch {
            throw AccountStorageError.keychainDeletionFailed
        }
    }

    // MARK: Rows

    /// Decodes to nil instead of failing the whole list.
    private struct Row: Decodable {
        let user: StoredUser?
        init(from decoder: any Decoder) { user = try? StoredUser(from: decoder) }
    }

    private func rows() -> [StoredUser] {
        guard let data = defaults.data(forKey: Self.storedUsersKey) else { return [] }
        return ((try? JSONDecoder().decode([Row].self, from: data)) ?? []).compactMap(\.user)
    }

    private func storedUsers(for accounts: [JellyfinAccount]) -> [StoredUser] {
        let byKey = Dictionary(rows().map { ($0.accountKey, $0) }) { first, _ in first }
        return accounts.map { byKey[$0.accountKey] ?? StoredUser($0) }
    }

    private func storedUser(for account: JellyfinAccount) -> StoredUser {
        rows().first { $0.accountKey == account.accountKey } ?? StoredUser(account)
    }
}

extension JellyfinAccount {
    init(_ user: StoredUser) {
        self.init(
            serverURL: user.server.url, serverId: user.server.id, serverName: user.server.name,
            userId: user.profile.id, username: user.profile.name)
    }
}

extension StoredUser {
    /// For a row that lacks fields only Kotatsu requires.
    fileprivate init(_ account: JellyfinAccount) {
        let serverId = account.serverId ?? ""
        self.init(
            profile: UserProfile(
                id: account.userId, name: account.username, serverId: serverId,
                primaryImageURL: account.primaryImageTag.flatMap {
                    JellyfinImageURLBuilder(serverURL: account.serverURL)
                        .userImage(userId: account.userId, tag: $0, quality: 90)
                }),
            server: Server(
                id: serverId, name: account.serverName ?? "", url: account.serverURL))
    }
}
