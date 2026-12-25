import Foundation

// Jellyfin sends group updates to the WebSocket a session has when they happen, and
// does not repeat them. A join or creation therefore needs the socket first, or its
// `GroupJoined` or refusal is lost.
extension JellyfinSyncPlayService {
    static let defaultSocketReadyTimeout: Duration = .seconds(3)
    /// The server registers the socket shortly after it completed the handshake, and
    /// then sends its first frame. How long to wait for one that never comes.
    static let socketRegistrationGrace: Duration = .milliseconds(500)

    /// Opens the socket if needed and waits until the server can reach us over it.
    /// Bounded, and never fails: without a socket the request is still worth sending,
    /// as the group can be described by the list and the socket opened later.
    ///
    /// Leaves the transport alone when the caller was superseded or cancelled before
    /// getting here: it would reopen a socket that `disconnect` closed meanwhile.
    ///
    /// The caller must check afterwards that it is still the newest change.
    func prepareSocket(for epoch: UInt64) async {
        guard !Task.isCancelled, isNewestMembershipChange(epoch) else { return }
        ensureSocketConnected()
        while !Task.isCancelled, isNewestMembershipChange(epoch),
            let deadline = socketReadyDeadline, deadline > .now
        {
            let wait = Task { _ = try? await Task.sleep(until: deadline, clock: .continuous) }
            socketReadyWait = wait
            await withTaskCancellationHandler {
                await wait.value
            } onCancel: {
                wait.cancel()
            }
        }
    }

    /// False once anything newer was started, even if it has not taken effect. A
    /// request that was not sent yet must then stay unsent: it would reach the server
    /// after the newer one and undo it there.
    func isNewestMembershipChange(_ epoch: UInt64) -> Bool {
        lastIssuedMembershipEpoch == epoch
    }

    func socketDidOpen(generation: UInt) {
        guard socketGeneration == generation, let deadline = socketReadyDeadline else { return }
        socketReadyDeadline = min(deadline, .now + Self.socketRegistrationGrace)
    }
}

/// Set on the task, as the session and its delegate belong to someone else.
final class SocketOpenObserver: NSObject, URLSessionWebSocketDelegate {
    private let onOpen: @Sendable () -> Void

    init(onOpen: @escaping @Sendable () -> Void) { self.onOpen = onOpen }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        onOpen()
    }
}
