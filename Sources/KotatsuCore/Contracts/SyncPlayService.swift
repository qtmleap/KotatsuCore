import Foundation

/// Why the server refused to let us into a group.
public enum SyncPlayRejectionReason: String, Sendable, Equatable {
    /// We may not see everything in the group's queue.
    case accessDenied
    case groupDoesNotExist
}

public enum SyncPlayError: Error, Sendable, Equatable {
    /// `groupId` is the id the join asked for.
    case joinRejected(groupId: String, reason: SyncPlayRejectionReason)
}

public protocol SyncPlayService: Sendable {
    /// The group the server confirmed we are in. Never one we are only joining:
    /// see `membershipState` and `pendingGroup`.
    var currentGroup: SyncPlayGroup? { get async }
    /// Tells a pending join from a confirmed membership. By default derived from
    /// `currentGroup`, for services whose joins are confirmed when they return.
    var membershipState: SyncPlayMembershipState { get async }
    var events: AsyncStream<SyncPlayEvent> { get }

    func availableGroups() async throws -> [SyncPlayGroup]
    func createGroup(name: String) async throws -> SyncPlayGroup
    /// Returns once the server accepted the request, which does not mean that it let
    /// us in: the group may still be pending. `SyncPlayEvent.groupChanged` confirms
    /// it, and `joinTimedOut` reports that nothing did, possibly before this returns.
    ///
    /// Throws `SyncPlayError.joinRejected` when the server refuses the join before
    /// this returns. One that arrives later is reported by
    /// `SyncPlayEvent.joinRejected` instead; each refusal is reported only once.
    func joinGroup(id: String) async throws
    func leaveGroup() async throws

    // Local user actions — propagated to all group members via the server.
    // Fire-and-forget: use the `send` variants to learn about a failure.
    func requestPlay(positionSeconds: TimeInterval) async
    func requestPause(positionSeconds: TimeInterval) async
    func requestSeek(positionSeconds: TimeInterval) async

    /// The same actions, returning only once the server accepted them. They throw
    /// `CancellationError` when cancelled and the request's error when it was not
    /// delivered. The group resumes and pauses at its own position.
    ///
    /// The defaults forward to the `request` variants, which cannot report a
    /// failure; play and pause then pass 0, as no position is known here.
    func sendPlay() async throws
    func sendPause() async throws
    func sendSeek(toSeconds positionSeconds: TimeInterval) async throws

    /// Replace the group's playlist with a single item and start playback
    /// there. All members receive a `PlayQueue` update on WebSocket. Only
    /// meaningful when we're actually in a group.
    func setNewQueue(itemIds: [String], startPositionSeconds: TimeInterval) async throws

    /// Report that the local player is loaded and ready to start (or
    /// resume from a pause). The server holds the group in Waiting until
    /// every member reports Ready, then broadcasts an Unpause command.
    /// Fire-and-forget: use `sendReady` to learn whether it was delivered.
    /// By default sends through `sendReady` and discards the error.
    func notifyReady(positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?) async

    /// `notifyReady` that returns only once the server accepted the report.
    /// Throws `CancellationError` when cancelled and the request's error when
    /// it was not delivered; the group then keeps waiting for this member.
    /// Deliberately has no default: a conformer must report its failures.
    func sendReady(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?)
        async throws

    /// Report that the local player has stalled and needs to rebuffer.
    /// Server transitions the group to Waiting so no one drifts ahead.
    /// Throws like `sendReady`; the group then plays on without us.
    func notifyBuffering(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?)
        async throws

    /// Tell the group to stop playback entirely. Throws like `sendReady`; the
    /// other members then keep playing.
    func stopGroup() async throws

    /// Server time minus local time in seconds; 0 until it has been measured.
    /// Subtract it from a command's `when` to get the local time to act at.
    var clockOffsetSeconds: TimeInterval { get async }

    /// Measures the server clock once and returns the best recent estimate, or
    /// nil if the measurement failed. Group membership keeps it fresh already.
    @discardableResult
    func refreshClockSync() async -> SyncPlayTimeSync?

    /// Drop the event transport and any pending reconnect without leaving the
    /// group. The next group request opens it again. A join still pending is given
    /// up, as nothing could confirm it any more.
    func disconnect() async

    /// Permanently tear the service down when its owner replaces it: closes
    /// the transport, forgets the group and finishes `events`. Local only; it
    /// does not leave the group on the server.
    func shutdown() async
}

extension SyncPlayService {
    public var membershipState: SyncPlayMembershipState {
        get async { await currentGroup.map { .joined($0) } ?? .none }
    }

    /// The group we asked to join and the server has not confirmed yet.
    public var pendingGroup: SyncPlayGroup? {
        get async {
            if case .joining(let group) = await membershipState { group } else { nil }
        }
    }

    public func sendPlay() async throws { await requestPlay(positionSeconds: 0) }
    public func sendPause() async throws { await requestPause(positionSeconds: 0) }
    public func sendSeek(toSeconds positionSeconds: TimeInterval) async throws {
        await requestSeek(positionSeconds: positionSeconds)
    }

    public func notifyReady(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
    ) async {
        try? await sendReady(
            positionSeconds: positionSeconds, isPlaying: isPlaying, playlistItemId: playlistItemId)
    }

    public var clockOffsetSeconds: TimeInterval { get async { 0 } }
    @discardableResult
    public func refreshClockSync() async -> SyncPlayTimeSync? { nil }
    public func disconnect() async {}
    public func shutdown() async {}
}
