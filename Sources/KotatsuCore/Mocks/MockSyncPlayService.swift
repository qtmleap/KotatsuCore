import Foundation

public actor MockSyncPlayService: SyncPlayService {
    private var _currentGroup: SyncPlayGroup?
    /// Thrown once by the next `sendReady`, then cleared.
    public private(set) var nextReadyError: (any Error)?
    private let eventContinuation: AsyncStream<SyncPlayEvent>.Continuation
    public nonisolated let events: AsyncStream<SyncPlayEvent>

    public init() {
        let stream = AsyncStream.makeStream(of: SyncPlayEvent.self)
        self.events = stream.stream
        self.eventContinuation = stream.continuation
    }

    public var currentGroup: SyncPlayGroup? { _currentGroup }

    public func setNextReadyError(_ error: (any Error)?) {
        nextReadyError = error
    }

    public func availableGroups() async throws -> [SyncPlayGroup] {
        try await Task.sleep(for: .milliseconds(300))
        return SampleData.syncPlayGroups
    }

    public func createGroup(name: String) async throws -> SyncPlayGroup {
        try await Task.sleep(for: .milliseconds(300))
        let group = SyncPlayGroup(
            id: "new-\(UUID().uuidString.prefix(8))",
            name: name,
            currentItemId: nil,
            participants: []
        )
        _currentGroup = group
        eventContinuation.yield(.groupChanged(group))
        return group
    }

    public func joinGroup(id: String) async throws {
        try await Task.sleep(for: .milliseconds(300))
        let group = SampleData.syncPlayGroups.first { $0.id == id } ?? SampleData.syncPlayGroups[0]
        _currentGroup = group
        eventContinuation.yield(.groupChanged(group))
    }

    public func leaveGroup() async throws {
        _currentGroup = nil
        eventContinuation.yield(.disconnected)
    }

    public func requestPlay(positionSeconds: TimeInterval) async {
        eventContinuation.yield(.play(positionSeconds: positionSeconds))
    }

    public func requestPause(positionSeconds: TimeInterval) async {
        eventContinuation.yield(.pause(positionSeconds: positionSeconds))
    }

    public func requestSeek(positionSeconds: TimeInterval) async {
        eventContinuation.yield(.seek(positionSeconds: positionSeconds))
    }

    public func setNewQueue(itemIds: [String], startPositionSeconds: TimeInterval) async throws {
        guard let itemId = itemIds.first else { return }
        eventContinuation.yield(
            .queueUpdated(
                itemId: itemId,
                playlistItemId: "mock-plitem-\(UUID().uuidString.prefix(8))",
                startPositionSeconds: startPositionSeconds,
                isPlaying: false
            ))
    }

    public func sendReady(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
    ) async throws {
        // The mock doesn't model the server-side ready gate, only its failure.
        guard let error = nextReadyError else { return }
        nextReadyError = nil
        throw error
    }

    public func notifyBuffering(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
    ) async {
        // No-op.
    }

    public func stopGroup() async {
        eventContinuation.yield(.stop)
    }
}
