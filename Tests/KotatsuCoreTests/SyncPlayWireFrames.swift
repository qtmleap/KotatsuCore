import Foundation

@testable import KotatsuCore

/// Builders for full-shape Jellyfin WebSocket frames (metadata included).
enum SyncPlayWireFrames {
    static let wireDate = "2026-01-02T03:04:05.123Z"

    static func json(_ object: Any) -> String {
        let data =
            (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func groupInfo(id: String, name: String, participants: [String] = []) -> [String: Any] {
        [
            "GroupId": id, "GroupName": name, "State": "Idle", "Participants": participants,
            "LastUpdatedAt": wireDate,
        ]
    }

    /// `SyncPlayCommand`; `groupId == nil` omits the key, `ticks == nil` sends null.
    static func command(
        _ name: String, groupId: String? = "group-1", playlistItemId: String = "pl-1",
        ticks: Int64? = 0
    ) -> String {
        var data: [String: Any] = [
            "PlaylistItemId": playlistItemId, "When": wireDate, "EmittedAt": wireDate,
            "PositionTicks": ticks.map { $0 as Any } ?? NSNull(), "Command": name,
        ]
        if let groupId { data["GroupId"] = groupId }
        return json(["MessageType": "SyncPlayCommand", "MessageId": "m-1", "Data": data])
    }

    static func groupUpdate(type: String, groupId: String? = "group-1", data: Any) -> String {
        var update: [String: Any] = ["Type": type, "Data": data]
        if let groupId { update["GroupId"] = groupId }
        return json(["MessageType": "SyncPlayGroupUpdate", "MessageId": "m-2", "Data": update])
    }

    /// `PlayQueue` update. `items` are (ItemId, PlaylistItemId); `index == nil` omits PlayingItemIndex.
    static func playQueue(
        groupId: String? = "group-1", reason: String = "NewPlaylist",
        items: [(String, String)]? = [("item-a", "pl-a"), ("item-b", "pl-b")], index: Int? = 1,
        startTicks: Int64 = 50_000_000, isPlaying: Bool = true
    ) -> String {
        var data: [String: Any] = [
            "Reason": reason, "LastUpdate": wireDate, "StartPositionTicks": startTicks,
            "IsPlaying": isPlaying, "RepeatMode": "RepeatNone", "ShuffleMode": "Sorted",
        ]
        if let items {
            data["Playlist"] = items.map { ["ItemId": $0.0, "PlaylistItemId": $0.1] }
        }
        if let index { data["PlayingItemIndex"] = index }
        return groupUpdate(type: "PlayQueue", groupId: groupId, data: data)
    }

    static func other(messageType: String, data: Any = [String: Any]()) -> String {
        json(["MessageType": messageType, "MessageId": "m-3", "Data": data])
    }
}

extension SyncPlayGroup {
    /// How a group is described while only its id is known.
    static func unnamed(_ id: String) -> SyncPlayGroup {
        SyncPlayGroupInfoDTO(
            groupId: id, groupName: nil, state: nil, participants: nil, lastUpdatedAt: nil
        ).toDomain()
    }
}

extension [SyncPlayEvent] {
    /// A join of a group unknown so far: pending once the server accepted it, and
    /// described once the list arrived.
    static func joining(_ group: SyncPlayGroup) -> [SyncPlayEvent] {
        [.groupJoining(.unnamed(group.id)), .groupJoining(group)]
    }
}
