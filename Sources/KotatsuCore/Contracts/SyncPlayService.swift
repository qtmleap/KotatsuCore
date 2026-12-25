import Foundation

public protocol SyncPlayService: Sendable {
    var currentGroup: SyncPlayGroup? { get async }
    var events: AsyncStream<SyncPlayEvent> { get }

    func availableGroups() async throws -> [SyncPlayGroup]
    func createGroup(name: String) async throws -> SyncPlayGroup
    func joinGroup(id: String) async throws
    func leaveGroup() async throws

    // Local user actions — propagated to all group members via the server.
    func requestPlay(positionSeconds: TimeInterval) async
    func requestPause(positionSeconds: TimeInterval) async
    func requestSeek(positionSeconds: TimeInterval) async

    /// Replace the group's playlist with a single item and start playback
    /// there. All members receive a `PlayQueue` update on WebSocket. Only
    /// meaningful when we're actually in a group.
    func setNewQueue(itemIds: [String], startPositionSeconds: TimeInterval) async throws

    /// Report that the local player is loaded and ready to start (or
    /// resume from a pause). The server holds the group in Waiting until
    /// every member reports Ready, then broadcasts an Unpause command.
    func notifyReady(positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?) async

    /// Report that the local player has stalled and needs to rebuffer.
    /// Server transitions the group to Waiting so no one drifts ahead.
    func notifyBuffering(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?) async

    /// Tell the group to stop playback entirely.
    func stopGroup() async

    /// Server time minus local time in seconds; 0 until it has been measured.
    /// Subtract it from a command's `when` to get the local time to act at.
    var clockOffsetSeconds: TimeInterval { get async }

    /// Measures the server clock once and returns the best recent estimate, or
    /// nil if the measurement failed. Group membership keeps it fresh already.
    @discardableResult
    func refreshClockSync() async -> SyncPlayTimeSync?

    /// Drop the event transport and any pending reconnect without leaving the
    /// group. The next group request opens it again.
    func disconnect() async

    /// Permanently tear the service down when its owner replaces it: closes
    /// the transport, forgets the group and finishes `events`. Local only; it
    /// does not leave the group on the server.
    func shutdown() async
}

extension SyncPlayService {
    public var clockOffsetSeconds: TimeInterval { get async { 0 } }
    @discardableResult
    public func refreshClockSync() async -> SyncPlayTimeSync? { nil }
    public func disconnect() async {}
    public func shutdown() async {}
}
