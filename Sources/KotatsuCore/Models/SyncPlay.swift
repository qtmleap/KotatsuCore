import Foundation

public struct SyncPlayGroup: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let currentItemId: String?
    public let participants: [SyncPlayParticipant]

    public init(
        id: String, name: String, currentItemId: String? = nil,
        participants: [SyncPlayParticipant] = []
    ) {
        self.id = id
        self.name = name
        self.currentItemId = currentItemId
        self.participants = participants
    }
}

public struct SyncPlayParticipant: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let userName: String
    public let isOnline: Bool

    public init(id: String, userName: String, isOnline: Bool) {
        self.id = id
        self.userName = userName
        self.isOnline = isOnline
    }
}

public enum SyncPlayEvent: Sendable, Hashable {
    /// Server issued an Unpause command. `positionSeconds` is where the
    /// server thinks playback should resume — the client should seek to it
    /// before hitting play so members converge, not drift.
    case play(positionSeconds: TimeInterval)
    case pause(positionSeconds: TimeInterval)
    case seek(positionSeconds: TimeInterval)
    /// Server issued a Stop command — the group's queue is being torn down,
    /// or the initiator hit /SyncPlay/Stop. Client should exit playback.
    case stop
    case groupChanged(SyncPlayGroup)
    case participantJoined(SyncPlayParticipant)
    case participantLeft(String)
    /// Server broadcasted a new playlist for the group. `playlistItemId` is
    /// the server-generated identifier for the current item; clients need
    /// it when calling `/SyncPlay/Ready`.
    case queueUpdated(
        itemId: String, playlistItemId: String, startPositionSeconds: TimeInterval, isPlaying: Bool)
    case disconnected
    /// The server refused a join after `joinGroup` had already returned. If a group
    /// is still published for it, that was never ours: `.groupChanged` follows with
    /// the confirmed membership it had replaced, or `.disconnected` without one.
    /// Otherwise the current membership is unaffected and nothing follows. A
    /// refusal during `joinGroup` is thrown by it and not repeated here.
    case joinRejected(groupId: String, reason: SyncPlayRejectionReason)
    /// Typed command with group/slot/time metadata. The real SDK emits this
    /// instead of the legacy `play`/`pause`/`seek`/`stop` cases.
    case command(SyncPlayCommand)
    /// Typed PlayQueue update. Item fields are nil when the queue has no
    /// current item. The real SDK emits this instead of `queueUpdated`.
    case queueChanged(SyncPlayQueueUpdate)
}
