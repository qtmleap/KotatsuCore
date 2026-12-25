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

/// Whether the server let us into a group. A join it accepted for processing may
/// still be refused, so the membership is only ours once it is `joined`.
public enum SyncPlayMembershipState: Sendable, Hashable {
    case none
    /// Asked to join, not confirmed yet. Ends within a bounded time. A group we
    /// are leaving for this one stays `SyncPlayService.currentGroup` until then.
    case joining(SyncPlayGroup)
    case joined(SyncPlayGroup)
}

/// `groupJoining`, `groupChanged` and `disconnected` each announce the whole
/// membership state: joining, joined and none.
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
    /// The confirmed membership: we joined this group, its description changed, or
    /// we are still in it after another join came to nothing.
    case groupChanged(SyncPlayGroup)
    /// A join awaits its confirmation, or the group it is for was described anew.
    /// Not a membership: until `groupChanged` or `disconnected` follows, the
    /// confirmed group is still the one of the last such event.
    case groupJoining(SyncPlayGroup)
    /// A join was neither confirmed nor refused in time and has been given up.
    /// `.groupChanged` with the confirmed membership follows, or `.disconnected`
    /// without one. A refusal that still arrives is not reported any more; a
    /// confirmation is, by `.groupChanged`.
    case joinTimedOut(groupId: String)
    case participantJoined(SyncPlayParticipant)
    case participantLeft(String)
    /// Server broadcasted a new playlist for the group. `playlistItemId` is
    /// the server-generated identifier for the current item; clients need
    /// it when calling `/SyncPlay/Ready`.
    case queueUpdated(
        itemId: String, playlistItemId: String, startPositionSeconds: TimeInterval, isPlaying: Bool)
    /// We are in no group and joining none.
    case disconnected
    /// The server refused a join after `joinGroup` had already returned. If it
    /// was still pending, `.groupChanged` follows with the confirmed membership, or
    /// `.disconnected` without one. Otherwise nothing follows. A
    /// refusal during `joinGroup` is thrown by it and not repeated here.
    case joinRejected(groupId: String, reason: SyncPlayRejectionReason)
    /// Typed command with group/slot/time metadata. The real SDK emits this
    /// instead of the legacy `play`/`pause`/`seek`/`stop` cases.
    case command(SyncPlayCommand)
    /// Typed PlayQueue update. Item fields are nil when the queue has no
    /// current item. The real SDK emits this instead of `queueUpdated`.
    case queueChanged(SyncPlayQueueUpdate)
}
