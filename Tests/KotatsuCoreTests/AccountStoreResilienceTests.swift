import XCTest

@testable import KotatsuCore

/// Neither a Keychain that refuses to delete nor an unreadable profile may make
/// an account or its credential disappear unnoticed.
final class AccountStoreResilienceTests: XCTestCase {
    private let suite = "app.jellyfin.tvos.tests.\(UUID().uuidString)"
    private let storage = FaultyStorage()
    /// Same raw user id on two endpoints, and another user next to them.
    private let a = account("shared", path: "a")
    private let b = account("shared", path: "b")
    private let c = account("other", path: "a")

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: - Failed deletion

    func testScopedDeletionFailureKeepsTheAccountSelectedAndUsable() async throws {
        let (service, http) = try makeService()
        try await add([c, a], to: service)
        storage.failRemovals = [JellyfinAccountStore.tokenKey(a)]

        await assertDeletionFails { try await service.signOut(self.a) }

        let current = await service.currentUser()
        XCTAssertEqual(current?.accountKey, a.accountKey)
        XCTAssertEqual(http.accessToken, "token-shared-a")
        try await assertTokens(service, [c: "token-other-a", a: "token-shared-a"])

        storage.failRemovals = []
        try await service.signOut(a)
        XCTAssertNil(storage.raw(JellyfinAccountStore.tokenKey(a)))
        XCTAssertNil(http.accessToken)
        try await assertTokens(service, [c: "token-other-a"])
    }

    func testLegacyDeletionFailureKeepsTheAccount() async throws {
        let (service, _) = try makeService()
        try await add([c, a], to: service)
        let legacyKey = JellyfinAccountStore.legacyTokenKey(rawId: "shared")
        storage.seed("legacy", legacyKey)
        storage.failRemovals = [legacyKey]

        await assertDeletionFails { try await service.signOut(self.a) }
        try await assertTokens(service, [c: "token-other-a", a: "legacy"])

        storage.failRemovals = []
        try await service.signOut(a)
        XCTAssertNil(storage.raw(legacyKey))
        XCTAssertNil(storage.raw(JellyfinAccountStore.tokenKey(a)))
        try await assertTokens(service, [c: "token-other-a"])
    }

    /// The legacy token is the only current one while it cannot be migrated, so
    /// it must outlive a failure to delete the outdated scoped copy.
    func testUnmigratedLegacyTokenIsNotDeletedBeforeTheScopedOne() throws {
        let store = try makeStore()
        store.saveUsers([a])
        let scopedKey = JellyfinAccountStore.tokenKey(a)
        storage.seed("outdated", scopedKey)
        storage.seed("in-use", JellyfinAccountStore.legacyTokenKey(rawId: "shared"))
        storage.failWrites = [scopedKey]
        storage.failRemovals = [scopedKey]

        XCTAssertThrowsError(try store.removeAccount(a))
        XCTAssertEqual(store.token(for: a), "in-use")
    }

    /// The migration fails once and would succeed if it were tried again: the
    /// deletion order must follow the attempt that chose the token in use.
    func testTransientMigrationFailureWithAStuckLegacyTokenKeepsACredential() throws {
        let store = try makeStore()
        store.saveUsers([a])
        let scopedKey = JellyfinAccountStore.tokenKey(a)
        let legacyKey = JellyfinAccountStore.legacyTokenKey(rawId: "shared")
        storage.seed("outdated", scopedKey)
        storage.seed("in-use", legacyKey)
        storage.failNextWrites = [scopedKey: 1]
        storage.failRemovals = [legacyKey]

        XCTAssertThrowsError(try store.removeAccount(a)) {
            XCTAssertEqual($0 as? AccountStorageError, .keychainDeletionFailed)
        }
        XCTAssertEqual(storage.failNextWrites[scopedKey], 0, "the transient fault was used up")
        XCTAssertEqual(store.users(), [a])
        XCTAssertEqual(store.token(for: a), "in-use")

        storage.failRemovals = []
        XCTAssertEqual(try store.removeAccount(a)?.token, "in-use")
        XCTAssertEqual(store.users(), [])
        XCTAssertNil(storage.raw(scopedKey))
        XCTAssertNil(storage.raw(legacyKey))
    }

    func testStrayTokensReportFailedDeletionToo() async throws {
        let (service, _) = try makeService()
        storage.failRemovals = [
            JellyfinAccountStore.tokenKey(a), JellyfinAccountStore.legacyTokenKey(rawId: "shared"),
        ]
        await assertDeletionFails { try await service.signOut(self.a) }
        await assertDeletionFails { try await service.signOut(userId: "shared") }
    }

    func testSigningOutOfAMissingRowStillClearsThePointer() async throws {
        let (service, http) = try makeService()
        try await add([a], to: service)
        try makeStore().saveUsers([])

        try await service.signOut(a)

        XCTAssertNil(try makeStore().currentAccountKeyValue)
        XCTAssertNil(http.accessToken)
        XCTAssertNil(storage.raw(JellyfinAccountStore.tokenKey(a)))
    }

    func testOfflineLogoutSucceedsAndLeavesNeighborsAlone() async throws {
        let (service, http) = try makeService()
        try await add([b, c, a], to: service)
        try await service.signOut(a)  // nothing listens on its port
        let current = await service.currentUser()
        XCTAssertNil(current)
        XCTAssertNil(http.accessToken)
        XCTAssertNil(storage.raw(JellyfinAccountStore.tokenKey(a)))
        try await assertTokens(service, [b: "token-shared-b", c: "token-other-a"])
    }

    // MARK: - Unreadable profiles

    func testCorruptRecordsAreQuarantinedOnceAndValidOnesKept() throws {
        let store = try makeStore()
        let corrupt = #"{"profile":{"id":"broken"}}"#
        try seedUsers([json(a), corrupt, "null", "7", json(c)])

        for _ in 0..<2 {
            XCTAssertEqual(store.users(), [a, c])
            XCTAssertEqual(quarantined(store), [corrupt, "null", "7"])
        }
    }

    func testLoginAfterCorruptionKeepsValidAccountsAndTheQuarantine() async throws {
        let (service, _) = try makeService()
        storage.seed("token-other-a", JellyfinAccountStore.tokenKey(c))
        try seedUsers([#"{"broken":true}"#, json(c)])

        try await add([b], to: service)

        try await assertTokens(service, [c: "token-other-a", b: "token-shared-b"])
        XCTAssertEqual(quarantined(try makeStore()), [#"{"broken":true}"#])
    }

    func testCorruptTopLevelBlobIsKeptByteForByteAcrossALogin() async throws {
        for blob in [#"[{"profile": tru"#, #"{ "not" : "a list" }"#, ""] {
            let (service, _) = try makeService()
            let store = try makeStore()
            store.defaults.removeObject(forKey: JellyfinAccountStore.corruptUsersKey)
            store.defaults.set(Data(blob.utf8), forKey: JellyfinAccountStore.storedUsersKey)

            let before = await service.storedUsers()
            XCTAssertEqual(before, [])
            try await add([a], to: service)

            try await assertTokens(service, [a: "token-shared-a"])
            XCTAssertEqual(quarantined(store), [blob])
            store.defaults.removeObject(forKey: JellyfinAccountStore.storedUsersKey)
        }
    }

    /// The legacy token could belong to the unreadable account on the other
    /// endpoint, whose server must not see it nor lose it to this one.
    func testLegacyTokenSharedWithACorruptRecordIsNotClaimed() throws {
        let store = try makeStore()
        try seedUsers([#"{"profile":{"id":"shared"}}"#, json(b)])
        storage.seed("legacy", JellyfinAccountStore.legacyTokenKey(rawId: "shared"))
        XCTAssertEqual(store.users(), [b])
        XCTAssertNil(store.token(for: b))
    }

    /// A raw id left by an old build may have meant the unreadable account.
    func testCurrentRawIdSharedWithACorruptRecordSelectsNobody() throws {
        let store = try makeStore()
        try seedUsers([#"{"profile":{"id":"shared"}}"#, json(b), json(c)])
        store.defaults.set("shared", forKey: JellyfinAccountStore.currentUserKey)
        for _ in 0..<2 {  // the second read finds the record already quarantined
            XCTAssertNil(store.currentAccount())
            XCTAssertNil(store.currentAccountKeyValue)
        }
        store.defaults.set("other", forKey: JellyfinAccountStore.currentUserKey)
        XCTAssertEqual(store.currentAccount(), c)
    }

    func testRawIdSharedWithACorruptRecordIsNotSignedOut() async throws {
        let (service, _) = try makeService()
        try seedUsers([#"{"profile":{"id":"shared"}}"#, json(b)])
        storage.seed("token-shared-b", JellyfinAccountStore.tokenKey(b))

        do {
            try await service.signOut(userId: "shared")
            XCTFail("the id may mean the unreadable account")
        } catch {
            XCTAssertEqual(error as? AccountStorageError, .ambiguousUserId("shared"))
        }
        let byRawId = await service.accessToken(for: "shared")
        XCTAssertNil(byRawId)
        try await assertTokens(service, [b: "token-shared-b"])

        try await service.signOut(b)  // the exact account is never ambiguous
        try await assertTokens(service, [:])
    }

    /// The legacy token may belong to the unreadable account, so removing the
    /// readable one must not depend on deleting it.
    func testRemovalIsNotBlockedByALegacyTokenOfACorruptRecord() throws {
        let store = try makeStore()
        let legacyKey = JellyfinAccountStore.legacyTokenKey(rawId: "shared")
        try seedUsers([#"{"profile":{"id":"shared"}}"#, json(b)])
        storage.seed("token-shared-b", JellyfinAccountStore.tokenKey(b))
        storage.seed("legacy", legacyKey)
        storage.failRemovals = [legacyKey]

        XCTAssertEqual(try store.removeAccount(b)?.token, "token-shared-b")
        XCTAssertEqual(store.users(), [])
        XCTAssertNil(storage.raw(JellyfinAccountStore.tokenKey(b)))
    }

    // MARK: - Helpers

    private static func account(_ id: String, path: String) -> StoredUser {
        StoredUser(
            profile: UserProfile(
                id: id, name: "\(id)-\(path)", serverId: path,
                primaryImageURL: URL(string: "http://127.0.0.1:1/\(path)/image?tag=1"),
                hasParentalControls: true),
            // Nothing listens on port 1, so every request there fails at once.
            server: Server(
                id: path, name: path, url: URL(string: "http://127.0.0.1:1")!.appending(path: path),
                version: "10.11"))
    }

    private func makeStore() throws -> JellyfinAccountStore {
        JellyfinAccountStore(
            keychain: storage, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    private func makeService() throws -> (JellyfinAuthService, JellyfinHTTPClient) {
        let http = JellyfinHTTPClient(server: a.server, deviceId: "resilience-test")
        let actorSuite = suite
        let defaults = try XCTUnwrap(UserDefaults(suiteName: actorSuite))
        return (JellyfinAuthService(http: http, storage: storage, defaults: defaults), http)
    }

    private func add(_ accounts: [StoredUser], to service: JellyfinAuthService) async throws {
        for account in accounts {
            try await service.addUser(
                account.profile, server: account.server,
                accessToken: "token-\(account.profile.name)")
        }
    }

    private func json(_ user: StoredUser) throws -> String {
        String(decoding: try JSONEncoder().encode(user), as: UTF8.self)
    }

    private func seedUsers(_ records: [String]) throws {
        try makeStore().defaults.set(
            Data("[\(records.joined(separator: ","))]".utf8),
            forKey: JellyfinAccountStore.storedUsersKey)
    }

    private func quarantined(_ store: JellyfinAccountStore) -> [String]? {
        (store.defaults.array(forKey: JellyfinAccountStore.corruptUsersKey) as? [Data])?
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private func assertDeletionFails(
        line: UInt = #line, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("a failed deletion must not look like a removal", line: line)
        } catch {
            XCTAssertEqual(
                error as? AccountStorageError, .keychainDeletionFailed, line: line)
        }
    }

    /// Exactly these accounts are stored, each with its own token.
    private func assertTokens(
        _ service: JellyfinAuthService, _ expected: [StoredUser: String], line: UInt = #line
    ) async throws {
        var actual: [StoredUser: String] = [:]
        for user in await service.storedUsers() {
            actual[user] = await service.accessToken(for: user) ?? "none"
        }
        XCTAssertEqual(actual, expected, line: line)
    }
}
