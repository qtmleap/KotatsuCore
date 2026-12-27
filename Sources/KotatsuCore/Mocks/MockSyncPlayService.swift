import Foundation

public actor MockSyncPlayService: SyncPlayService {
    private var _currentGroup: SyncPlayGroup?
    private var joiningGroup: SyncPlayGroup?
    private var holdsJoins = false
    /// Thrown once by the next `sendReady`, then cleared.
    public private(set) var nextReadyError: (any Error)?
    /// Thrown once by the next `notifyBuffering`, then cleared.
    public private(set) var nextBufferingError: (any Error)?
    /// Thrown once by the next `stopGroup`, then cleared.
    public private(set) var nextStopError: (any Error)?
    /// Runs before each `send` control. What it throws is what the control fails with.
    private var controlHandler: (@Sendable (Control) async throws -> Void)?
    /// The group's position, tracked like the server does: consumers seek to the
    /// position of an event, so a stale one would rewind them.
    private var anchorSeconds: TimeInterval = 0
    private var playingSince: ContinuousClock.Instant?
    /// A new queue starts playing with the first Ready.
    private var startsOnReady = false
    private let eventContinuation: AsyncStream<SyncPlayEvent>.Continuation
    public nonisolated let events: AsyncStream<SyncPlayEvent>

    public enum Control: Sendable, Equatable {
        case play
        case pause
        case seek(toSeconds: TimeInterval)
    }

    public init() {
        let stream = AsyncStream.makeStream(of: SyncPlayEvent.self)
        self.events = stream.stream
        self.eventContinuation = stream.continuation
    }

    public var currentGroup: SyncPlayGroup? { _currentGroup }

    public var membershipState: SyncPlayMembershipState {
        joiningGroup.map { .joining($0) } ?? _currentGroup.map { .joined($0) } ?? .none
    }

    /// Leaves later joins pending until `confirmPendingJoin` or
    /// `timeOutPendingJoin`. By default a join is confirmed right away.
    public func setHoldsJoins(_ holdsJoins: Bool) {
        self.holdsJoins = holdsJoins
    }

    public func confirmPendingJoin() {
        guard let group = joiningGroup else { return }
        enter(group)
    }

    public func timeOutPendingJoin() {
        guard let group = joiningGroup else { return }
        joiningGroup = nil
        eventContinuation.yield(.joinTimedOut(groupId: group.id))
        eventContinuation.yield(_currentGroup.map { .groupChanged($0) } ?? .disconnected)
    }

    private func enter(_ group: SyncPlayGroup) {
        joiningGroup = nil
        _currentGroup = group
        eventContinuation.yield(.groupChanged(group))
    }

    public func setNextReadyError(_ error: (any Error)?) {
        nextReadyError = error
    }

    public func setNextBufferingError(_ error: (any Error)?) {
        nextBufferingError = error
    }

    public func setNextStopError(_ error: (any Error)?) {
        nextStopError = error
    }

    /// Script the outcome of `sendPlay`, `sendPause` and `sendSeek`; nil lets them
    /// all succeed. The `request` variants go through it too and ignore the error.
    public func setControlHandler(_ handler: (@Sendable (Control) async throws -> Void)?) {
        controlHandler = handler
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
        enter(group)
        return group
    }

    public func joinGroup(id: String) async throws {
        try await Task.sleep(for: .milliseconds(300))
        let group = SampleData.syncPlayGroups.first { $0.id == id } ?? SampleData.syncPlayGroups[0]
        guard holdsJoins else { return enter(group) }
        joiningGroup = group
        eventContinuation.yield(.groupJoining(group))
    }

    public func leaveGroup() async throws {
        joiningGroup = nil
        _currentGroup = nil
        eventContinuation.yield(.disconnected)
    }

    public func requestPlay(positionSeconds: TimeInterval) async {
        try? await play(at: positionSeconds)
    }

    public func requestPause(positionSeconds: TimeInterval) async {
        try? await pause(at: positionSeconds)
    }

    public func requestSeek(positionSeconds: TimeInterval) async {
        try? await sendSeek(toSeconds: positionSeconds)
    }

    public func sendPlay() async throws { try await play(at: nil) }

    public func sendPause() async throws { try await pause(at: nil) }

    public func sendSeek(toSeconds positionSeconds: TimeInterval) async throws {
        try await controlHandler?(.seek(toSeconds: positionSeconds))
        moveGroup(to: positionSeconds, isPlaying: playingSince != nil)
        eventContinuation.yield(.seek(positionSeconds: positionSeconds))
    }

    private func play(at position: TimeInterval?) async throws {
        try await controlHandler?(.play)
        let position = position ?? groupPosition
        moveGroup(to: position, isPlaying: true)
        eventContinuation.yield(.play(positionSeconds: position))
    }

    private func pause(at position: TimeInterval?) async throws {
        try await controlHandler?(.pause)
        let position = position ?? groupPosition
        moveGroup(to: position, isPlaying: false)
        eventContinuation.yield(.pause(positionSeconds: position))
    }

    private var groupPosition: TimeInterval {
        guard let playingSince else { return anchorSeconds }
        return anchorSeconds + (ContinuousClock.now - playingSince) / .seconds(1)
    }

    private func moveGroup(to position: TimeInterval, isPlaying: Bool) {
        anchorSeconds = position
        playingSince = isPlaying ? .now : nil
    }

    public func setNewQueue(itemIds: [String], startPositionSeconds: TimeInterval) async throws {
        guard let itemId = itemIds.first else { return }
        moveGroup(to: startPositionSeconds, isPlaying: false)
        startsOnReady = true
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
        if let error = nextReadyError {
            nextReadyError = nil
            throw error
        }
        guard startsOnReady else { return }
        startsOnReady = false
        moveGroup(to: positionSeconds, isPlaying: true)
    }

    public func notifyBuffering(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
    ) async throws {
        // The mock doesn't model the group waiting for us, only the failure.
        if let error = nextBufferingError {
            nextBufferingError = nil
            throw error
        }
    }

    public func stopGroup() async throws {
        if let error = nextStopError {
            nextStopError = nil
            throw error
        }
        eventContinuation.yield(.stop)
    }
}
