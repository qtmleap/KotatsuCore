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

    /// The group we are in or, while `provisionalEpoch` is set, only joining. The
    /// transport serves both; `currentGroup` publishes only a confirmed one.
    var _currentGroup: SyncPlayGroup? {
        didSet {
            // Same group identity (e.g. a GroupJoined refresh in another
            // UUID spelling) keeps the record; any other change drops it.
            if oldValue.map({ Self.normalizedId($0.id) })
                != _currentGroup.map({ Self.normalizedId($0.id) })
            {
                hasGroupActionOnCurrentSocket = false
            }
            // Whatever replaces a provisional group is better informed.
            provisionalEpoch = nil
        }
    }
    /// The epoch of the join behind `_currentGroup` while the server has not
    /// confirmed it. See `joinGroup`.
    var provisionalEpoch: UInt64? {
        didSet {
            if provisionalEpoch == nil {
                confirmedGroupBehindProvisional = nil
                confirmationDeadline = nil
            }
        }
    }
    /// The confirmed membership that a provisional group was published over. It
    /// is still ours if that join was refused, as the server checks a join before
    /// it leaves the previous group. Never set without `provisionalEpoch`.
    var confirmedGroupBehindProvisional: SyncPlayGroup?
    /// When the provisional group is given up. Set exactly while there is one, and
    /// kept when it is only described anew.
    var confirmationDeadline: ContinuousClock.Instant? {
        didSet { scheduleConfirmationTimeout() }
    }
    /// Sleeps until `confirmationDeadline`.
    var confirmationTask: Task<Void, Never>?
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
    /// Until when a membership change waits for the current socket; nil when it is
    /// ready or there is none. See `prepareSocket`.
    var socketReadyDeadline: ContinuousClock.Instant? {
        didSet { socketReadyWait?.cancel() }
    }
    /// The wait of the newest membership change; cancelling it makes it look again.
    var socketReadyWait: Task<Void, Never>?
    /// The epochs of the joins, creations and leaves that have not returned yet.
    var pendingMembershipRequests: Set<UInt64> = []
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
    /// Joins the server has not answered over the socket yet, by epoch. A newer
    /// change that takes effect drops them. See `joinGroup`.
    var unresolvedJoins: [UInt64: SyncPlayUnresolvedJoin] = [:]

    /// The last list read, to describe a group before the next one arrives.
    var lastListedGroups: [SyncPlayGroup] = []

    let urlSession: URLSession
    let reconnectDelays: [Duration]
    let keepAliveInterval: Duration
    let sendKeepAlive: KeepAliveSender
    /// How long a join or creation waits for a connecting socket.
    let socketReadyTimeout: Duration
    /// How long a creation answered with 204 waits for its `GroupJoined`.
    let groupJoinedGrace: Duration
    /// How long a join that returned unconfirmed can still take a refusal.
    let joinResolutionTimeout: Duration
    /// How long the server has to confirm a join it accepted.
    let joinConfirmationTimeout: Duration

    let eventContinuation: AsyncStream<SyncPlayEvent>.Continuation
    public nonisolated let events: AsyncStream<SyncPlayEvent>

    /// `reconnectDelays` are the waits before each successive reconnect of a
    /// dropped socket while in a group; the last one repeats. Empty disables
    /// automatic reconnects. `joinConfirmationTimeout` is how long a join may stay
    /// pending before `SyncPlayEvent.joinTimedOut` gives it up.
    public init(
        http: JellyfinHTTPClient,
        urlSession: URLSession = .shared,
        reconnectDelays: [Duration] = JellyfinSyncPlayService.defaultReconnectDelays,
        joinConfirmationTimeout: Duration = JellyfinSyncPlayService.defaultJoinConfirmationTimeout
    ) {
        self.init(
            http: http, urlSession: urlSession, reconnectDelays: reconnectDelays,
            keepAliveInterval: .seconds(30),
            sendKeepAlive: { try await $0.send(.string(#"{"MessageType":"KeepAlive"}"#)) },
            joinConfirmationTimeout: joinConfirmationTimeout)
    }

    /// Timing- and keepalive-injecting initializer for transport tests.
    init(
        http: JellyfinHTTPClient,
        urlSession: URLSession,
        reconnectDelays: [Duration],
        keepAliveInterval: Duration,
        sendKeepAlive: @escaping KeepAliveSender,
        socketReadyTimeout: Duration = JellyfinSyncPlayService.defaultSocketReadyTimeout,
        groupJoinedGrace: Duration = .seconds(3),
        joinResolutionTimeout: Duration = .seconds(30),
        joinConfirmationTimeout: Duration = JellyfinSyncPlayService.defaultJoinConfirmationTimeout
    ) {
        self.http = http
        self.urlSession = urlSession
        self.reconnectDelays = reconnectDelays
        self.keepAliveInterval = keepAliveInterval
        self.sendKeepAlive = sendKeepAlive
        self.socketReadyTimeout = socketReadyTimeout
        self.groupJoinedGrace = groupJoinedGrace
        self.joinResolutionTimeout = joinResolutionTimeout
        self.joinConfirmationTimeout = joinConfirmationTimeout
        let (events, continuation) = AsyncStream<SyncPlayEvent>.makeStream()
        self.events = events
        self.eventContinuation = continuation
    }

    deinit {
        confirmationTask?.cancel()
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
        // Its confirmation could only come over the socket.
        if provisionalEpoch != nil { dropProvisionalGroup() }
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

    public var currentGroup: SyncPlayGroup? {
        provisionalEpoch == nil ? _currentGroup : confirmedGroupBehindProvisional
    }

    public var membershipState: SyncPlayMembershipState {
        guard let group = _currentGroup else { return .none }
        return provisionalEpoch == nil ? .joined(group) : .joining(group)
    }

    // MARK: - Membership epoch

    /// Call when a membership change starts, before its first suspension.
    func beginMembershipChange() -> UInt64 {
        lastIssuedMembershipEpoch += 1
        // An older change still waiting for the socket gives way.
        socketReadyWait?.cancel()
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
        unresolvedJoins = unresolvedJoins.filter { $0.key >= epoch }
        if let creation = pendingCreation, creation.epoch < epoch {
            pendingCreation = nil
            creation.graceTask?.cancel()
        }
        return true
    }

    // MARK: - Group management

    public func leaveGroup() async throws {
        let epoch = beginMembershipChange()
        pendingMembershipRequests.insert(epoch)
        defer { finishMembershipRequest(epoch) }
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
        try? await sendPlay()
    }

    public func requestPause(positionSeconds: TimeInterval) async {
        try? await sendPause()
    }

    public func requestSeek(positionSeconds: TimeInterval) async {
        try? await sendSeek(toSeconds: positionSeconds)
    }

    public func sendPlay() async throws {
        // The spec's Unpause endpoint takes no body — server uses the
        // group's own tracked position for the resumption anchor. We used
        // to send an extra Seek here to force our local position onto the
        // group; that behaviour is now covered by the server pushing back
        // a Seek command inside its Unpause broadcast when catch-up is
        // needed, so double-writing was just adding races.
        try await deliverGroupAction("sendPlay", SyncPlayUnpauseRequest())
    }

    public func sendPause() async throws {
        try await deliverGroupAction("sendPause", SyncPlayPauseRequest())
    }

    public func sendSeek(toSeconds positionSeconds: TimeInterval) async throws {
        try await deliverGroupAction(
            "sendSeek",
            SyncPlaySeekRequest(positionTicks: PlaybackTicks.ticks(fromSeconds: positionSeconds)))
    }

    // MARK: - Queue + client state

    public func setNewQueue(itemIds: [String], startPositionSeconds: TimeInterval) async throws {
        let ticks = PlaybackTicks.ticks(fromSeconds: startPositionSeconds)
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
                positionTicks: PlaybackTicks.ticks(fromSeconds: positionSeconds),
                isPlaying: isPlaying,
                playlistItemId: playlistItemId,
                when: serverNow
            ))
    }

    public func notifyBuffering(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
    ) async throws {
        try await deliverGroupAction(
            "notifyBuffering",
            SyncPlayBufferingRequest(
                positionTicks: PlaybackTicks.ticks(fromSeconds: positionSeconds),
                isPlaying: isPlaying,
                playlistItemId: playlistItemId,
                when: serverNow
            ))
    }

    public func stopGroup() async throws {
        try await deliverGroupAction("stopGroup", SyncPlayStopRequest())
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
