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

    let urlSession: URLSession
    let reconnectDelays: [Duration]
    let keepAliveInterval: Duration
    let sendKeepAlive: KeepAliveSender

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

    /// Keepalive-injecting initializer for transport tests.
    init(
        http: JellyfinHTTPClient,
        urlSession: URLSession,
        reconnectDelays: [Duration],
        keepAliveInterval: Duration,
        sendKeepAlive: @escaping KeepAliveSender
    ) {
        self.http = http
        self.urlSession = urlSession
        self.reconnectDelays = reconnectDelays
        self.keepAliveInterval = keepAliveInterval
        self.sendKeepAlive = sendKeepAlive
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
        disconnectSocket()
    }

    public func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        clockSyncTask?.cancel()
        disconnectSocket()
        _currentGroup = nil
        eventContinuation.finish()
    }

    // MARK: - Public state

    public var currentGroup: SyncPlayGroup? { _currentGroup }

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

    public func createGroup(name: String) async throws -> SyncPlayGroup {
        hasGroupActionOnCurrentSocket = false
        // Snapshot the group list BEFORE creation so the 204 branch has a way
        // to identify the freshly-created group (see fallback below).
        let priorIds = Set(((try? await http.send(SyncPlayListRequest())) ?? []).map(\.groupId))

        let response = try await http.send(SyncPlayNewGroupRequest(groupName: name))

        let dto: SyncPlayGroupInfoDTO
        if let response {
            // Happy path — server returned 200 with the GroupInfoDto.
            dto = response
        } else {
            // 204 fallback: server confirmed creation but didn't hand us the
            // DTO. Re-fetch `/List` and pick the group that wasn't there
            // before — that's ours. Server-side the caller is auto-joined
            // to the new group, so it must be in the list.
            let after = try await http.send(SyncPlayListRequest())
            guard let created = after.first(where: { !priorIds.contains($0.groupId) }) else {
                throw JellyfinAPIError.decoding(
                    underlying:
                        "SyncPlay/New succeeded but no new group was found in /SyncPlay/List"
                )
            }
            dto = created
        }

        let group = dto.toDomain()
        // The service may have been shut down while the request was in flight.
        guard !isShutDown else { return group }
        _currentGroup = group
        ensureSocketConnected()
        scheduleClockSync()
        eventContinuation.yield(.groupChanged(group))
        return group
    }

    public func joinGroup(id: String) async throws {
        hasGroupActionOnCurrentSocket = false
        _ = try await http.send(SyncPlayJoinRequest(groupId: id))
        let groups = try await availableGroups()
        guard !isShutDown else { return }
        if let group = groups.first(where: { $0.id == id }) {
            _currentGroup = group
            eventContinuation.yield(.groupChanged(group))
        }
        ensureSocketConnected()
        scheduleClockSync()
    }

    public func leaveGroup() async throws {
        hasGroupActionOnCurrentSocket = false
        _ = try await http.send(SyncPlayLeaveRequest())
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

    public func notifyReady(
        positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
    ) async {
        await sendGroupAction(
            "notifyReady",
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
        recordGroupAction()
        do {
            _ = try await http.send(request)
        } catch {
            logger.warning(
                "\(name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }
}
