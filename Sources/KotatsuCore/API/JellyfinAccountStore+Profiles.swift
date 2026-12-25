import Foundation

// Reading the stored profiles without ever losing one that cannot be decoded.
extension JellyfinAccountStore {
    /// The profiles that can be decoded. Anything else is moved to
    /// `corruptUsersKey` first, so that the next save cannot erase it, and the
    /// readable profiles are written back.
    func loadUsers() -> [StoredUser] {
        transaction {
            guard let stored = defaults.object(forKey: Self.storedUsersKey) else { return [] }
            if let data = stored as? Data,
                let users = try? JSONDecoder().decode([StoredUser].self, from: data)
            {
                return users
            }
            return salvageUsers(from: stored)
        }
    }

    /// How many stored profiles have each raw user id. An unreadable profile
    /// counts too: the id, or a legacy token under it, may be the one of that
    /// account. Call it after `loadUsers()`, which does the quarantining.
    func rawIdCounts(_ users: [StoredUser]) -> [String: Int] {
        Dictionary(grouping: users.map(\.profile.id) + corruptRawIds(), by: \.self)
            .mapValues(\.count)
    }

    /// The raw user ids of quarantined profiles, where still legible.
    private func corruptRawIds() -> [String] {
        quarantinedRecords().compactMap { record in
            let object = try? JSONSerialization.jsonObject(with: record) as? [String: Any]
            return (object?["profile"] as? [String: Any])?["id"] as? String
        }
    }

    private func salvageUsers(from stored: Any) -> [StoredUser] {
        guard let data = stored as? Data,
            let elements = try? JSONSerialization.jsonObject(with: data) as? [Any]
        else {
            // Not a list at all: keep the bytes exactly as they were.
            let bytes =
                stored as? Data
                ?? (try? PropertyListSerialization.data(
                    fromPropertyList: stored, format: .binary, options: 0))
            quarantine(bytes.map { [$0] } ?? [])
            defaults.removeObject(forKey: Self.storedUsersKey)
            return []
        }
        var users: [StoredUser] = []
        var corrupt: [Data] = []
        for element in elements {
            guard
                let record = try? JSONSerialization.data(
                    withJSONObject: element, options: [.fragmentsAllowed, .sortedKeys])
            else { continue }
            if let user = try? JSONDecoder().decode(StoredUser.self, from: record) {
                users.append(user)
            } else {
                corrupt.append(record)
            }
        }
        quarantine(corrupt)
        saveUsers(users)
        return users
    }

    private func quarantinedRecords() -> [Data] {
        defaults.array(forKey: Self.corruptUsersKey) as? [Data] ?? []
    }

    private func quarantine(_ records: [Data]) {
        var all = quarantinedRecords()
        for record in records where !all.contains(record) { all.append(record) }
        defaults.set(all, forKey: Self.corruptUsersKey)
        AppLogger.warning("Quarantined \(records.count) unreadable stored profile record(s)")
    }
}
