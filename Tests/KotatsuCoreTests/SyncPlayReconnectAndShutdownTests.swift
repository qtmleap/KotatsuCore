import XCTest

@testable import KotatsuCore

/// Transport lifecycle against a real WebSocket server: automatic reconnects,
/// their backoff, and permanent shutdown.
final class SyncPlayReconnectAndShutdownTests: XCTestCase {
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [SyncPlayEvent] = []
        private var finished = false
        func append(_ event: SyncPlayEvent) { lock.withLock { items.append(event) } }
        func finish() { lock.withLock { finished = true } }
        var all: [SyncPlayEvent] { lock.withLock { items } }
        var isFinished: Bool { lock.withLock { finished } }
    }

    private struct Fixture {
        let server: SyncPlayWireServer
        let service: JellyfinSyncPlayService
        let log: EventLog
    }

    private struct SendFailure: Error {}

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        /// True exactly once.
        func take() -> Bool {
            lock.withLock {
                defer { taken = true }
                return !taken
            }
        }
    }

    /// Joins group-1 over the real REST path with an open WebSocket, or, with
    /// `holdUpgrade`, one whose handshake the server never answers.
    private func makeFixture(
        holdUpgrade: Bool = false,
        delays: [Duration] = [.milliseconds(10)],
        keepAliveInterval: Duration = .seconds(60),
        sendKeepAlive: @escaping JellyfinSyncPlayService.KeepAliveSender = { _ in }
    ) async throws -> Fixture {
        let server = try SyncPlayWireServer(holdUpgrade: holdUpgrade)
        let port = try await server.start()
        let session = URLSession(configuration: .ephemeral)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let service = JellyfinSyncPlayService(
            http: JellyfinHTTPClient(
                server: Server(id: "s", name: "s", url: url), accessToken: "synthetic-token",
                userId: "user", deviceId: "device"),
            urlSession: session, reconnectDelays: delays, keepAliveInterval: keepAliveInterval,
            sendKeepAlive: sendKeepAlive)
        let log = EventLog()
        let consumer = Task {
            for await event in service.events { log.append(event) }
            log.finish()
        }
        addTeardownBlock {
            await service.shutdown()
            consumer.cancel()
            session.invalidateAndCancel()
            server.stop()
        }
        _ = try await service.createGroup(name: "Fake")
        if !holdUpgrade { try await server.waitForSocket() }
        return Fixture(server: server, service: service, log: log)
    }

    private func waitUntil(
        _ what: String, _ condition: () async -> Bool
    ) async throws {
        for _ in 0..<1000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SyncPlayWireServer.WireError.timeout(what)
    }

    /// Sends a frame and waits for its event: the client is really listening.
    private func assertDelivers(_ f: Fixture, seconds: TimeInterval) async throws {
        try await f.server.sendText(
            SyncPlayWireFrames.command("Seek", ticks: Int64(seconds * 10_000_000)))
        try await waitUntil("seek \(seconds)") {
            f.log.all.contains {
                if case .command(let c) = $0 { return c.positionSeconds == seconds }
                return false
            }
        }
    }

    // MARK: - Shutdown

    func testShutdownClosesEverythingAndStaysDown() async throws {
        let f = try await makeFixture()
        let socket = await f.service.socketTask
        let task = try XCTUnwrap(socket)

        await f.service.shutdown()

        try await waitUntil("events to finish") { f.log.isFinished }
        try await waitUntil("socket to close") { task.state == .completed }
        let group = await f.service.currentGroup
        XCTAssertNil(group)
        XCTAssertFalse(f.log.all.contains(.disconnected))

        // REST still answers, but nothing may reopen the socket.
        _ = try await f.service.availableGroups()
        _ = try await f.service.createGroup(name: "Late")
        try await f.service.joinGroup(id: "group-2")
        let after = await f.service.socketTask
        let lateState = await f.service.membershipState
        XCTAssertNil(after)
        XCTAssertEqual(lateState, .none)
        XCTAssertEqual(f.server.upgradeAttempts.count, 1)
    }

    func testShutdownCancelsAPendingReconnect() async throws {
        let f = try await makeFixture(delays: [.milliseconds(300)])
        f.server.dropSocket()
        try await waitUntil("a scheduled reconnect") { await f.service.reconnectTask != nil }

        await f.service.shutdown()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(f.server.upgradeAttempts.count, 1)
    }

    /// The listen loop holds the actor strongly while suspended in `receive()`,
    /// so only `shutdown()` ending that call lets the service go.
    func testShutdownReleasesAServiceSuspendedInReceive() async throws {
        let server = try SyncPlayWireServer()
        let port = try await server.start()
        let session = URLSession(configuration: .ephemeral)
        addTeardownBlock {
            session.invalidateAndCancel()
            server.stop()
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        weak var weakService: JellyfinSyncPlayService?
        do {
            let service = JellyfinSyncPlayService(
                http: JellyfinHTTPClient(
                    server: Server(id: "s", name: "s", url: url), accessToken: "synthetic-token",
                    userId: "user", deviceId: "device"),
                urlSession: session)
            weakService = service
            _ = try await service.createGroup(name: "Fake")
            // A delivered frame proves the loop is running; it then goes
            // straight back to `receive()` on a silent server.
            try await server.waitForSocket()
            var events = service.events.makeAsyncIterator()
            _ = await events.next()  // .groupChanged from createGroup
            try await server.sendText(SyncPlayWireFrames.command("Seek", ticks: 0))
            guard case .command = await events.next() else {
                return XCTFail("the frame was not delivered")
            }
            await service.shutdown()
        }
        let released = ContinuousClock.now
        try await waitUntil("the service to deallocate") { weakService == nil }
        // Far below the 30 s keepalive sleep, which must not be what frees it.
        XCTAssertLessThan(ContinuousClock.now - released, .seconds(5))
    }

    /// `disconnect()` is the reversible one: membership and `events` survive.
    func testDisconnectKeepsTheGroupAndAllowsReopening() async throws {
        let f = try await makeFixture()
        await f.service.disconnect()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(f.server.upgradeAttempts.count, 1, "a deliberate close must not reconnect")
        let group = await f.service.currentGroup
        XCTAssertEqual(group?.id, "group-1")

        _ = try await f.service.availableGroups()
        try await waitUntil("the reopened socket") { f.server.upgradeCount == 2 }
        try await assertDelivers(f, seconds: 7)
        XCTAssertFalse(f.log.all.contains(.disconnected))
    }

    // MARK: - Reconnect

    func testDroppedSocketReconnectsWithBackoffThenResets() async throws {
        let delays: [Duration] = [.milliseconds(50), .milliseconds(150), .milliseconds(300)]
        let f = try await makeFixture(delays: delays)

        let dropped = ContinuousClock.now
        f.server.dropSocket(refusingNext: 2)
        try await waitUntil("the reconnected socket") { f.server.upgradeCount == 2 }

        // Attempts: the original, two refused, one accepted. Only lower bounds
        // are asserted; a busy machine can make a wait longer, never shorter.
        let attempts = f.server.upgradeAttempts
        XCTAssertEqual(attempts.count, 4)
        XCTAssertGreaterThanOrEqual(attempts[1] - dropped, delays[0])
        XCTAssertGreaterThanOrEqual(attempts[2] - attempts[1], delays[1])
        XCTAssertGreaterThanOrEqual(attempts[3] - attempts[2], delays[2])

        // Connecting alone does not prove a healthy socket; a frame does.
        let beforeFrame = await f.service.reconnectAttempt
        XCTAssertEqual(beforeFrame, 3)
        try await assertDelivers(f, seconds: 9)
        let afterFrame = await f.service.reconnectAttempt
        XCTAssertEqual(afterFrame, 0)

        let group = await f.service.currentGroup
        XCTAssertEqual(group?.id, "group-1")
        XCTAssertFalse(f.log.all.contains(.disconnected))
    }

    func testLastDelayRepeatsOnceTheListIsExhausted() async throws {
        let cap = Duration.milliseconds(100)
        let f = try await makeFixture(delays: [.milliseconds(5), cap])
        f.server.dropSocket(refusingNext: 5)
        try await waitUntil("the reconnected socket") { f.server.upgradeCount == 2 }

        // The original, one after the short delay, then five after the cap; all
        // but the first of those are past the end of the list.
        let attempts = f.server.upgradeAttempts
        XCTAssertEqual(attempts.count, 7)
        for i in attempts.indices.dropFirst(2) {
            XCTAssertGreaterThanOrEqual(attempts[i] - attempts[i - 1], cap, "attempt \(i)")
        }
    }

    /// The app polls the group list every few seconds, which must not turn a
    /// long backoff into a reconnect per poll.
    func testPollingGroupsDoesNotShortCircuitAPendingBackoff() async throws {
        let delay = Duration.seconds(1)
        let f = try await makeFixture(delays: [delay])
        let dropped = ContinuousClock.now
        f.server.dropSocket()
        try await waitUntil("a scheduled reconnect") { await f.service.reconnectTask != nil }

        for _ in 0..<3 { _ = try await f.service.availableGroups() }

        try await waitUntil("the reconnected socket") { f.server.upgradeCount == 2 }
        let attempts = f.server.upgradeAttempts
        XCTAssertEqual(attempts.count, 2)
        XCTAssertGreaterThanOrEqual(attempts[1] - dropped, delay)
        try await assertDelivers(f, seconds: 5)
    }

    /// A reconnect that fires but cannot open a socket is no longer pending, so
    /// the next poll has to be able to connect.
    func testPollingReconnectsAfterABackoffThatCouldNotConnect() async throws {
        let f = try await makeFixture(delays: [.milliseconds(50)])
        let http = await f.service.http
        http.updateCredentials(accessToken: nil, userId: "user")
        f.server.dropSocket()
        try await waitUntil("the reconnect to fire") {
            let attempt = await f.service.reconnectAttempt
            let pending = await f.service.reconnectTask
            return attempt == 1 && pending == nil
        }
        XCTAssertEqual(f.server.upgradeAttempts.count, 1)

        http.updateCredentials(accessToken: "synthetic-token", userId: "user")
        _ = try await f.service.availableGroups()
        try await waitUntil("the reconnected socket") { f.server.upgradeCount == 2 }
        try await assertDelivers(f, seconds: 6)
    }

    func testLeavingTheGroupCancelsAPendingReconnect() async throws {
        let f = try await makeFixture(delays: [.milliseconds(300)])
        f.server.dropSocket()
        try await waitUntil("a scheduled reconnect") { await f.service.reconnectTask != nil }
        try await f.service.leaveGroup()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(f.server.upgradeAttempts.count, 1)
    }

    /// Runs the first socket's loop to its end while the second one is live.
    func testStaleListenLoopDoesNotClobberTheNewerSocket() async throws {
        let f = try await makeFixture()
        let firstSocket = await f.service.socketTask
        let oldTask = try XCTUnwrap(firstSocket)
        let oldGeneration = await f.service.socketGeneration
        await f.service.disconnect()
        _ = try await f.service.availableGroups()
        try await waitUntil("the second socket") { f.server.upgradeCount == 2 }
        let current = await f.service.socketTask
        XCTAssertNotNil(current)
        XCTAssertFalse(current === oldTask)

        await f.service.listenLoop(task: oldTask, generation: oldGeneration)

        let after = await f.service.socketTask
        let pending = await f.service.reconnectTask
        XCTAssertTrue(after === current)
        XCTAssertNil(pending)
        try await assertDelivers(f, seconds: 11)
        XCTAssertEqual(f.server.upgradeAttempts.count, 2)
    }

    /// The server side stays open and silent, so only the failed keepalive can
    /// reveal the dead socket. The sender completes a real send first, which
    /// proves the first handshake is done before the failure.
    func testKeepAliveFailureClosesTheSocketAndReconnects() async throws {
        let firstSend = Flag()
        let f = try await makeFixture(
            keepAliveInterval: .milliseconds(50),
            sendKeepAlive: { task in
                try await task.send(.string("{}"))
                if firstSend.take() { throw SendFailure() }
            })
        try await waitUntil("the reconnected socket") { f.server.upgradeCount == 2 }
        try await assertDelivers(f, seconds: 13)
        XCTAssertFalse(f.log.all.contains(.disconnected))
        let group = await f.service.currentGroup
        XCTAssertEqual(group?.id, "group-1")
    }

    /// A handshake that never completes must be abandoned and retried too.
    func testKeepAliveFailureWhileConnectingRetriesTheHandshake() async throws {
        let f = try await makeFixture(
            holdUpgrade: true, keepAliveInterval: .milliseconds(50),
            sendKeepAlive: { _ in throw SendFailure() })
        try await waitUntil("a second handshake") { f.server.upgradeAttempts.count >= 2 }
        XCTAssertEqual(f.server.upgradeCount, 0)
        let group = await f.service.currentGroup
        XCTAssertEqual(group?.id, "group-1")
        XCTAssertFalse(f.log.all.contains(.disconnected))
    }
}
