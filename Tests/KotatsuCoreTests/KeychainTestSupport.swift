import Foundation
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

/// Keychain fault injection through the internal `CredentialStorage` seam.
final class FaultyStorage: CredentialStorage, @unchecked Sendable {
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
    func setString(_ value: String, forKey key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if failWrites.contains(key) { return false }
        if let count = failNextWrites[key], count > 0 {
            failNextWrites[key] = count - 1
            return false
        }
        items[key] = value
        if failReadsAfterWrite.contains(key) { unreadable.insert(key) }
        return true
    }
    var failRemovals: Set<String> = []
    func removeValue(forKey key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if failRemovals.contains(key) { return false }
        items.removeValue(forKey: key)
        return true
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
