import Foundation

// The `/socket` transport: connect, listen, keep alive, reconnect.
extension JellyfinSyncPlayService {
    typealias KeepAliveSender = @Sendable (URLSessionWebSocketTask) async throws -> Void

    public static let defaultReconnectDelays: [Duration] = [
        .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30),
    ]

    /// Records an action before dispatch, so its WebSocket rejection may arrive
    /// before or after the HTTP response. Membership/socket transitions reset
    /// the record; an old request completion must never restore it.
    /// `socketTask` denotes the allocated current transport, which may still
    /// be connecting. It does not assert that the handshake has completed.
    func recordGroupAction() {
        hasGroupActionOnCurrentSocket = _currentGroup != nil && socketTask != nil
    }

    /// Opens the socket now unless one is already allocated. With
    /// `cancelPendingReconnect: false` a scheduled reconnect keeps its backoff
    /// delay instead of being replaced by an immediate attempt.
    func ensureSocketConnected(cancelPendingReconnect: Bool = true) {
        guard !isShutDown else { return }
        if !cancelPendingReconnect, reconnectTask != nil { return }
        if socketTask != nil {
            AppLogger.debug("SyncPlay WS: already connected")
            return
        }
        guard let token = http.accessToken, !token.isEmpty else {
            AppLogger.warning("SyncPlay WS: no access token, refusing to connect")
            return
        }
        let scheme = http.server.url.scheme?.lowercased() == "https" ? "wss" : "ws"
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = http.server.url.host
        comps.port = http.server.url.port
        var basePath = http.server.url.path
        if basePath.hasSuffix("/") { basePath.removeLast() }
        comps.path = basePath + "/socket"
        comps.queryItems = [
            URLQueryItem(name: "ApiKey", value: token),
            URLQueryItem(name: "deviceId", value: http.deviceId),
        ]
        guard let url = comps.url else {
            AppLogger.error("SyncPlay WS: could not build socket URL")
            return
        }
        AppLogger.info("SyncPlay WS: connecting")
        reconnectTask?.cancel()
        reconnectTask = nil
        socketGeneration += 1
        let generation = socketGeneration
        let task = urlSession.webSocketTask(with: url)
        self.socketTask = task
        hasGroupActionOnCurrentSocket = false
        socketReadyDeadline = .now + socketReadyTimeout
        task.delegate = SocketOpenObserver { [weak self] in
            Task { [weak self] in await self?.socketDidOpen(generation: generation) }
        }
        task.resume()
        listenerTask = Task { [weak self] in
            await self?.listenLoop(task: task, generation: generation)
        }
        // Jellyfin's server pushes a `ForceKeepAlive` frame right after
        // handshake indicating its own idle timeout — the safe default is
        // to ping every 30 seconds regardless, well under the usual 60s
        // Jellyfin cutoff. Without this the socket goes silent, the server
        // eventually drops it, and every SyncPlay command misses.
        keepAliveTask = Task { [weak self] in
            await self?.keepAliveLoop(task: task, generation: generation)
        }
    }

    /// Closes the current socket and drops any pending reconnect. Bumping the
    /// generation makes the old loops exit without touching shared state.
    func disconnectSocket() {
        cancelReconnect()
        socketGeneration += 1
        listenerTask?.cancel()
        listenerTask = nil
        keepAliveTask?.cancel()
        keepAliveTask = nil
        socketTask?.cancel(with: .goingAway, reason: nil)
        socketTask = nil
        socketReadyDeadline = nil
        hasGroupActionOnCurrentSocket = false
    }

    func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
    }

    /// Reopens a dropped socket after a growing, capped delay, for as long as
    /// we are in a group. Emits nothing: the server-side membership survives a
    /// dropped socket, so consumers must not see it as leaving.
    func scheduleReconnect() {
        guard !isShutDown, _currentGroup != nil,
            let longest = reconnectDelays.last
        else { return }
        let delay =
            reconnectAttempt < reconnectDelays.count ? reconnectDelays[reconnectAttempt] : longest
        reconnectAttempt += 1
        AppLogger.info("SyncPlay WS: reconnect attempt \(reconnectAttempt) in \(delay)")
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.reconnect()
        }
    }

    /// Runs inside `reconnectTask`, so cancellation is still observable here.
    private func reconnect() {
        guard !Task.isCancelled else { return }
        // The delay has elapsed. Clear the handle even if no socket can be
        // opened below, or it would hold off `availableGroups()` forever.
        reconnectTask = nil
        guard _currentGroup != nil else { return }
        ensureSocketConnected()
    }

    func listenLoop(task: URLSessionWebSocketTask, generation: UInt) async {
        AppLogger.info("SyncPlay WS: listen loop started")
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard socketGeneration == generation else { return }
                reconnectAttempt = 0
                socketReadyDeadline = nil
                handle(message: message)
            } catch {
                let nsError = error as NSError
                AppLogger.warning("SyncPlay WS: receive ended — \(nsError.domain) \(nsError.code)")
                // A replaced or deliberately closed socket owns nothing here.
                guard socketGeneration == generation else { return }
                socketTask = nil
                socketReadyDeadline = nil
                hasGroupActionOnCurrentSocket = false
                keepAliveTask?.cancel()
                keepAliveTask = nil
                // A failed socket does not end the server-side membership.
                // Explicit leave/rejection paths still publish disconnected.
                if _currentGroup != nil {
                    scheduleReconnect()
                } else if pendingMembershipRequests.isEmpty {
                    // A join or creation in flight is not a leave, and opens the
                    // socket again itself.
                    eventContinuation.yield(.disconnected)
                }
                return
            }
        }
        AppLogger.info("SyncPlay WS: listen loop cancelled")
    }

    /// Client-side keepalive. Jellyfin expects periodic `KeepAlive` frames
    /// or it will drop the socket after a minute or so. Silent socket ≡
    /// missed SyncPlay commands, which is invisible to the user until they
    /// wonder why pause doesn't propagate.
    func keepAliveLoop(task: URLSessionWebSocketTask, generation: UInt) async {
        while !Task.isCancelled, socketGeneration == generation {
            try? await Task.sleep(for: keepAliveInterval)
            if Task.isCancelled { return }
            do {
                try await sendKeepAlive(task)
                if _currentGroup != nil { scheduleClockSync() }
            } catch {
                let nsError = error as NSError
                AppLogger.warning(
                    "SyncPlay WS: keepalive send failed — \(nsError.domain) \(nsError.code)")
                // `receive()` can stay pending on a half-dead socket. Closing it
                // ends `listenLoop`, which owns the cleanup and the reconnect.
                task.cancel(with: .goingAway, reason: nil)
                return
            }
        }
    }

    /// WebSocket message router. Jellyfin's socket multiplexes many message
    /// types onto the same connection; we only care about `SyncPlayCommand`
    /// (Unpause/Pause/Stop/Seek from the server) and `SyncPlayGroupUpdate`
    /// (membership/state/queue changes). Everything else is dropped.
    private func handle(message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .string(let s):
            guard let d = s.data(using: .utf8) else { return }
            data = d
        case .data(let d):
            data = d
        @unknown default: return
        }
        // Log every raw frame we see so a session-registration bug where
        // the server drops us from group broadcasts is visible in the log
        // rather than silent. Capped at 300 chars so a big PlayQueue payload
        // doesn't drown the file.
        let raw =
            String(data: data, encoding: .utf8).map { AppLogger.redactedText($0) } ?? "<binary>"
        AppLogger.debug("SyncPlay WS raw ← \(raw.prefix(300))")
        do {
            // First peek at MessageType to pick the right typed decoder —
            // decoding the whole polymorphic envelope in one pass would
            // require modelling every message variant, so the two-pass
            // approach keeps the surface area small.
            let envelope = try JellyfinJSON.decoder.decode(WebSocketMessageDTO.self, from: data)
            switch envelope.messageType {
            case "SyncPlayCommand":
                AppLogger.info("SyncPlay WS ← SyncPlayCommand (\(data.count) bytes)")
                handleSyncPlayCommand(data: data)
            case "SyncPlayGroupUpdate":
                AppLogger.info("SyncPlay WS ← SyncPlayGroupUpdate (\(data.count) bytes)")
                handleSyncPlayGroupUpdate(data: data)
            case "ForceKeepAlive":
                // Server telling us its idle-timeout. Our own keepalive
                // loop already sends every 30s, well under any sane
                // timeout, so we just log and move on.
                AppLogger.debug("SyncPlay WS ← ForceKeepAlive")
            case "KeepAlive":
                break
            default:
                AppLogger.debug("SyncPlay WS ← \(envelope.messageType) (ignored)")
            }
        } catch {
            AppLogger.warning("SyncPlay WS: decode ignored — \(Self.describe(error))")
        }
    }
}
