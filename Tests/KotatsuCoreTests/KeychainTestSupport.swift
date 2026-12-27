import Foundation
import JellyfinSDK
import Security

@testable import KotatsuCore

extension KeychainStore {
    /// Test utility: deletes every item stored under this store's unique
    /// service, so scoped and legacy keys are both cleaned up.
    func removeEntireService() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Keychain fault injection through the SDK's `JellyfinSecretStore` seam.
final class FaultyStorage: JellyfinSecretStore, @unchecked Sendable {
    struct Fault: Error {}
    private let lock = NSLock()
    private var items: [String: String] = [:]
    var failWrites: Set<String> = []
    var failNextWrites: [String: Int] = [:]
    var failReadsAfterWrite: Set<String> = []
    private var unreadable: Set<String> = []

    func string(forKey key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return unreadable.contains(key) ? nil : items[key]
    }
    func set(_ value: String, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if failWrites.contains(key) { throw Fault() }
        if let count = failNextWrites[key], count > 0 {
            failNextWrites[key] = count - 1
            throw Fault()
        }
        items[key] = value
        if failReadsAfterWrite.contains(key) { unreadable.insert(key) }
    }
    var failRemovals: Set<String> = []
    func remove(_ key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if failRemovals.contains(key) { throw Fault() }
        items.removeValue(forKey: key)
    }
    func raw(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return items[key]
    }
    func seed(_ value: String, _ key: String) {
        lock.lock()
        defer { lock.unlock() }
        items[key] = value
    }
}
