import Foundation
import os

/// Real `SyncPlayService`. Owns two responsibilities:
///
/// * REST calls to `/SyncPlay/*` for group management + playback commands.
/// * A `URLSessionWebSocketTask` connected to `/socket?ApiKey=...` that
///   receives `GroupUpdate` messages and translates them into
///   `SyncPlayEvent`s on the public `AsyncStream`.
public actor JellyfinSyncPlayService: SyncPlayService {
    let http: JellyfinHTTPClient
    let logger = Logger(subsystem: "app.jellyfin.tvos", category: "syncplay")

    var _currentGroup: SyncPlayGroup? {
        didSet {
            // Same group identity (e.g. a GroupJoined refresh in another
            // UUID spelling) keeps the record; any other change drops it.
            if oldValue.map({ Self.normalizedId($0.id) })
                != _currentGroup.map({ Self.normalizedId($0.id) })
            {
                hasGroupActionOnCurrentSocket = false
            }
        }
    }
    /// True once a group REST action was dispatched while a group was cached
    /// and the current socket was allocated. Only then may a zero-GUID
    /// `NotInGroup` be read as rejecting the cached group. Known limit: an
    /// obsolete unscoped rejection arriving after a new join AND a new action
    /// is fundamentally uncorrelated; we only guard the post-join, pre-action
    /// window.
    var hasGroupActionOnCurrentSocket = false
    var socketTask: URLSessionWebSocketTask?
    var listenerTask: Task<Void, Never>?
    var keepAliveTask: Task<Void, Never>?
    /// Bumped whenever the socket is opened or dropped, so a loop that outlives
    /// its own socket can tell it no longer owns the shared state.
    var socketGeneration: UInt = 0
    var isShutDown = false
    /// Non-nil only while a backoff delay is pending.
    var reconnectTask: Task<Void, Never>?
    /// Failed attempts since the last received frame; indexes `reconnectDelays`.
    var reconnectAttempt = 0
    var clockEstimator = SyncPlayClockEstimator()
    /// Non-nil only while a background clock measurement is running.
    var clockSyncTask: Task<Void, Never>?
    /// Non-nil only while `createGroup` is in flight and nothing newer took over.
    var pendingCreation: SyncPlayPendingCreation?
    /// The newest membership change that took effect. Every create, join, leave,
    /// disconnect and shutdown carries its own epoch and may publish its outcome
    /// only while that epoch is still this one.
    var membershipEpoch: UInt64 = 0
    /// The last epoch handed out. Runs ahead of `membershipEpoch` while a change
    /// awaits the server, so that one which fails supersedes nothing.
    var lastIssuedMembershipEpoch: UInt64 = 0
    /// Counts `GroupJoined` frames, so that a join can tell whether the server
    /// moved us elsewhere while it was awaiting a response.
    var groupJoinedCount: UInt64 = 0

    let urlSession: URLSession
    let reconnectDelays: [Duration]
    let keepAliveInterval: Duration
    let sendKeepAlive: KeepAliveSender
    /// How long a creation answered with 204 waits for its `GroupJoined`.
    let groupJoinedGrace: Duration

    let eventContinuation: AsyncStream<SyncPlayEvent>.Continuation
    public nonisolated let events: AsyncStream<SyncPlayEvent>

    /// `reconnectDelays` are the waits before each successive reconnect of a
    /// dropped socket while in a group; the last one repeats. Empty disables
    /// automatic reconnects.
    public init(
        http: JellyfinHTTPClient,
        urlSession: URLSession = .shared,
        reconnectDelays: [Duration] = JellyfinSyncPlayService.defaultReconnectDelays
    ) {
        self.init(
            http: http, urlSession: urlSession, reconnectDelays: reconnectDelays,
            keepAliveInterval: .seconds(30),
            sendKeepAlive: { try await $0.send(.string(#"{"MessageType":"KeepAlive"}"#)) })
    }

    /// Timing- and keepalive-injecting initializer for transport tests.
    init(
        http: JellyfinHTTPClient,
        urlSession: URLSession,
        reconnectDelays: [Duration],
        keepAliveInterval: Duration,
        sendKeepAlive: @escaping KeepAliveSender,
        groupJoinedGrace: Duration = .seconds(3)
    ) {
        self.http = http
        self.urlSession = urlSession
        self.reconnectDelays = reconnectDelays
        self.keepAliveInterval = keepAliveInterval
        self.sendKeepAlive = sendKeepAlive
        self.groupJoinedGrace = groupJoinedGrace
        let (events, continuation) = AsyncStream<SyncPlayEvent>.makeStream()
        self.events = events
        self.eventContinuation = continuation
    }

    deinit {
        reconnectTask?.cancel()
        clockSyncTask?.cancel()
        listenerTask?.cancel()
        keepAliveTask?.cancel()
        socketTask?.cancel(with: .goingAway, reason: nil)
        eventContinuation.finish()
    }

    // MARK: - Lifecycle

    public func disconnect() async {
        // A change still in flight must not reopen the transport afterwards.
        commitMembershipChange(beginMembershipChange())
        disconnectSocket()
    }

    public func shutdown() async {
        guard !isShutDown else { return }
        commitMembershipChange(beginMembershipChange())
        isShutDown = true
        clockSyncTask?.cancel()
        disconnectSocket()
        _currentGroup = nil
        eventContinuation.finish()
    }

    // MARK: - Public state

    public var currentGroup: SyncPlayGroup? { _currentGroup }

    // MARK: - Membership epoch

    /// Call when a membership change starts, before its first suspension.
    func beginMembershipChange() -> UInt64 {
        lastIssuedMembershipEpoch += 1
        return lastIssuedMembershipEpoch
    }

    /// Call once a change took effect. Supersedes every older one, including a
    /// creation still trying to identify its group.
    /// - Returns: false when a newer change already took effect or the service was
    ///   shut down; the caller then neither touches the membership nor emits.
    @discardableResult
    func commitMembershipChange(_ epoch: UInt64) -> Bool {
        guard !isShutDown, epoch > membershipEpoch else { return false }
        membershipEpoch = epoch
        if let creation = pendingCreation, creation.epoch < epoch {
            pendingCreation = nil
            creation.graceTask?.cancel()
        }
        return true
    }

    // MARK: - Group management

    public func availableGroups() async throws -> [SyncPlayGroup] {
        // Piggy-back on the periodic /List poll to keep the WebSocket alive.
        // Jellyfin's group broadcast targets the SessionIds that were
        // registered when /SyncPlay/Join arrived; if our WS wasn't already
        // connected at that moment the server may not associate later WS
        // traffic with the group, and we'd silently miss every
        // SyncPlayGroupUpdate. Opening the socket up-front avoids that
        // ordering trap. A poll must not cut a pending backoff short, though.
        ensureSocketConnected(cancelPendingReconnect: false)
        let groups = try await http.send(SyncPlayListRequest())
        return groups.map { $0.toDomain() }
    }

    public func joinGroup(id: String) async throws {
        let epoch = beginMembershipChange()
        let priorJoinedCount = groupJoinedCount
        hasGroupActionOnCurrentSocket = false
        _ = try await http.send(SyncPlayJoinRequest(groupId: id))
        guard commitMembershipChange(epoch) else { return }
        let groups = try await availableGroups()
        guard membershipEpoch == epoch else { return }
        // `GroupJoined` frames arrive in the order the server applied them. If
        // one came in meanwhile and we are not in this group, it was overtaken.
        let isOvertaken =
            groupJoinedCount != priorJoinedCount
            && _currentGroup.map { Self.normalizedId($0.id) } != Self.normalizedId(id)
        if !isOvertaken, let group = groups.first(where: { $0.id == id }) {
            _currentGroup = group
            eventContinuation.yield(.groupChanged(group))
        }
        ensureSocketConnected()
        scheduleClockSync()
    }

    public func leaveGroup() async throws {
        let epoch = beginMembershipChange()
        hasGroupActionOnCurrentSocket = false
        _ = try await http.send(SyncPlayLeaveRequest())
        guard commitMembershipChange(epoch) else { return }
        _currentGroup = nil
        // Reconnecting only serves a member.
        cancelReconnect()
        eventContinuation.yield(.disconnected)
    }

    // MARK: - Playback commands

    public func requestPlay(positionSeconds: TimeInterval) async {
        // The spec's Unpause endpoint takes no body — server uses the
        // group's own tracked position for the resumption anchor. We used
        // to send an extra Seek here to force our local position onto the
        // group; that behaviour is now covered by the server pushing back
        // a Seek command inside its Unpause broadcast when catch-up is
        // needed, so double-writing was just adding races.
        await sendGroupAction("requestPlay", SyncPlayUnpauseRequest())
    }

    public func requestPause(positionSeconds: TimeInterval) async {
        await sendGroupAction("requestPause", SyncPlayPauseRequest())
    }

    public func requestSeek(positionSeconds: TimeInterval) async {
        await sendGroupAction(
            "requestSeek", SyncPlaySeekRequest(positionTicks: Int64(positionSeconds * 10_000_000)))
    }

    // MARK: - Queue + client state

    public func setNewQueue(itemIds: [String], startPositionSeconds: TimeInterval) async throws {
        let ticks = Int64(startPositionSeconds * 10_000_000)
        recordGroupAction()
        _ = try await http.send(
            SyncPlaySetNewQueueRequest(itemIds: itemIds, startPositionTicks: ticks))
    }

    public func sendReady(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
    ) async throws {
        try await deliverGroupAction(
            "sendReady",
            SyncPlayReadyRequest(
                positionTicks: Int64(positionSeconds * 10_000_000),
                isPlaying: isPlaying,
                playlistItemId: playlistItemId,
                when: serverNow
            ))
    }

    public func notifyBuffering(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
    ) async {
        await sendGroupAction(
            "notifyBuffering",
            SyncPlayBufferingRequest(
                positionTicks: Int64(positionSeconds * 10_000_000),
                isPlaying: isPlaying,
                playlistItemId: playlistItemId,
                when: serverNow
            ))
    }

    public func stopGroup() async {
        await sendGroupAction("stopGroup", SyncPlayStopRequest())
    }

    /// Sends a fire-and-forget group command; a failure is only logged.
    private func sendGroupAction<R: JFRequest>(_ name: String, _ request: R) async {
        try? await deliverGroupAction(name, request)
    }

    /// Sends a group command; a failure is logged and rethrown.
    private func deliverGroupAction<R: JFRequest>(_ name: String, _ request: R) async throws {
        recordGroupAction()
        do {
            _ = try await http.send(request)
        } catch {
            logger.warning(
                "\(name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            throw error
        }
    }
}
