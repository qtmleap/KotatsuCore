import XCTest

@testable import KotatsuCore

/// The server reports the outcome of a join or creation only to a WebSocket that is
/// already open, so the request must not overtake the socket.
final class SyncPlaySocketOrderingTests: XCTestCase {
    private static let join = "/SyncPlay/Join"
    private static let new = "/SyncPlay/New"
    private static let requests: [(path: String, send: Send)] = [
        (join, { try await $0.joinGroup(id: "group-2") }),
        (new, { _ = try await $0.createGroup(name: "Fake") }),
    ]
    private typealias Send = @Sendable (JellyfinSyncPlayService) async throws -> Void

    // MARK: - Order

    func testAColdRequestWaitsForTheSocketToOpen() async throws {
        for (path, send) in Self.requests {
            let f = try await makeFixture(holdUpgrade: true)
            let sending = Task { try await send(f.service) }
            try await f.server.waitForPendingUpgrade()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(f.server.log.contains(path), "\(f.server.log)")

            try f.server.releaseUpgrade()
            try await sending.value
            assertSocketOpened(before: path, in: f.server.log)
        }
    }

    func testARequestDuringABackoffReconnectsFirst() async throws {
        for (path, send) in Self.requests {
            let f = try await makeFixture(reconnectDelays: [.seconds(600)])
            try await f.service.joinGroup(id: "group-2")
            f.server.dropSocket()
            try await waitUntil("a scheduled reconnect") { await f.service.reconnectTask != nil }
            let before = f.server.log.count

            try await send(f.service)
            assertSocketOpened(before: path, in: Array(f.server.log.dropFirst(before)))
        }
    }

    /// The refusal is sent when the join arrives, and only over an open socket.
    func testAColdJoinReceivesItsRefusal() async throws {
        let f = try await makeFixture(
            joinFrame: SyncPlayWireFrames.groupUpdate(
                type: "LibraryAccessDenied", groupId: "group-2", data: ""))
        let error = await thrownError { try await f.service.joinGroup(id: "group-2") }
        // The list may answer before the frame was read, which reports it by event.
        if let error {
            XCTAssertEqual(
                error as? SyncPlayError,
                .joinRejected(groupId: "group-2", reason: .accessDenied))
        } else {
            try await waitUntil("the refusal") { await f.service.currentGroup == nil }
        }
        let group = await f.service.currentGroup
        XCTAssertNil(group)
    }

    func testAColdJoinReceivesItsConfirmation() async throws {
        let f = try await makeFixture(
            joinFrame: SyncPlayWireFrames.groupUpdate(
                type: "GroupJoined", groupId: "group-2",
                data: SyncPlayWireFrames.groupInfo(id: "group-2", name: "Other")))
        try await f.service.joinGroup(id: "group-2")
        try await waitUntil("the confirmation") {
            let group = await f.service.currentGroup
            let provisional = await f.service.provisionalEpoch
            return group?.id == "group-2" && provisional == nil
        }
    }

    // MARK: - Readiness

    func testTheFirstFrameMakesTheSocketReady() async throws {
        let f = try await makeFixture(socketReadyTimeout: .seconds(600))
        await f.service.ensureSocketConnected()
        let connecting = await f.service.socketReadyDeadline
        XCTAssertNotNil(connecting)
        try await f.server.sendText(SyncPlayWireFrames.other(messageType: "ForceKeepAlive"))
        try await waitUntil("readiness") { await f.service.socketReadyDeadline == nil }
    }

    func testAHangingHandshakeOnlyDelaysTheRequest() async throws {
        for (path, send) in Self.requests {
            let f = try await makeFixture(
                holdUpgrade: true, socketReadyTimeout: .milliseconds(100))
            try await send(f.service)
            XCTAssertTrue(f.server.log.contains(path))
            XCTAssertEqual(f.server.upgradeCount, 0)
        }
    }

    /// Not a leave: consumers would take it for the end of the group.
    func testARefusedHandshakeNeitherDelaysNorDisconnects() async throws {
        for (path, send) in Self.requests {
            let f = try await makeFixture(socketReadyTimeout: .seconds(600))
            f.server.dropSocket(refusingNext: 1)
            try await send(f.service)
            XCTAssertTrue(f.server.log.contains(path))
            try await f.server.waitForSocket()

            await f.service.shutdown()
            var events: [SyncPlayEvent] = []
            for await event in f.service.events { events.append(event) }
            XCTAssertFalse(events.contains(.disconnected), "\(events)")
            XCTAssertFalse(events.isEmpty)
        }
    }

    func testARequestWithoutATokenDoesNotWait() async throws {
        let f = try await makeFixture(socketReadyTimeout: .seconds(600), token: nil)
        try await f.service.joinGroup(id: "group-2")
        XCTAssertFalse(f.server.log.contains("/socket"))
    }

    // MARK: - Superseded or cancelled while waiting

    /// Sent now, it would undo the leave on the server.
    func testALeaveDuringTheWaitKeepsTheRequestUnsent() async throws {
        for (path, send) in Self.requests {
            let f = try await makeFixture(holdUpgrade: true, socketReadyTimeout: .seconds(600))
            let sending = Task { try await send(f.service) }
            try await waitUntilWaiting(f)
            try await f.service.leaveGroup()
            let error = await thrownError { try await sending.value }
            XCTAssertEqual(error is CancellationError, path == Self.new)
            XCTAssertFalse(f.server.log.contains(path), "\(f.server.log)")
        }
    }

    /// The creation resumes after the transport was closed on purpose.
    func testADisconnectDuringThePriorListKeepsTheSocketClosed() async throws {
        let f = try await makeFixture(heldPath: "/SyncPlay/List")
        let creating = Task { _ = try await f.service.createGroup(name: "Fake") }
        try await f.server.waitForHeldRequest()
        try await f.server.waitForSocket()
        await f.service.disconnect()
        let closedGeneration = await f.service.socketGeneration

        try f.server.releaseHeldResponse()
        let error = await thrownError { try await creating.value }
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        // Bumped by every attempt to open a socket, even one still connecting.
        let generation = await f.service.socketGeneration
        XCTAssertEqual(generation, closedGeneration)
        let socket = await f.service.socketTask
        XCTAssertNil(socket)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(f.server.upgradeAttempts.count, 1)
        XCTAssertFalse(f.server.log.contains(Self.new), "\(f.server.log)")
    }

    func testOnlyTheNewerOfTwoWaitingJoinsIsSent() async throws {
        let f = try await makeFixture(holdUpgrade: true, socketReadyTimeout: .seconds(600))
        let older = Task { try await f.service.joinGroup(id: "group-1") }
        try await waitUntilWaiting(f)
        let newer = Task { try await f.service.joinGroup(id: "group-2") }
        try await older.value
        XCTAssertFalse(f.server.log.contains(Self.join))
        try f.server.releaseUpgrade()
        try await newer.value
        XCTAssertEqual(f.server.log.filter { $0 == Self.join }.count, 1)
        let group = await f.service.currentGroup
        XCTAssertEqual(group?.id, "group-2")
    }

    func testCancellationEndsTheWait() async throws {
        for (path, send) in Self.requests {
            let f = try await makeFixture(holdUpgrade: true, socketReadyTimeout: .seconds(600))
            let sending = Task { try await send(f.service) }
            try await waitUntilWaiting(f)
            sending.cancel()
            let error = await thrownError { try await sending.value }
            XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
            XCTAssertFalse(f.server.log.contains(path))
        }
    }

    /// It answers an earlier request, as this join was not sent yet.
    func testARefusalDuringTheWaitIsNotTakenForThisJoin() async throws {
        let f = try await makeFixture(holdUpgrade: true)
        let joining = Task { try await f.service.joinGroup(id: "group-2") }
        try await waitUntilWaiting(f)
        let frame = SyncPlayWireFrames.groupUpdate(
            type: "GroupDoesNotExist", groupId: "00000000-0000-0000-0000-000000000000", data: "")
        await f.service.handleSyncPlayGroupUpdate(data: Data(frame.utf8))
        try f.server.releaseUpgrade()
        try await joining.value
        let group = await f.service.currentGroup
        XCTAssertEqual(group?.id, "group-2")
    }

    // MARK: - Helpers

    private struct Fixture {
        let server: SyncPlayWireServer
        let service: JellyfinSyncPlayService
    }

    /// Nothing was requested yet, not even the group list, so there is no socket.
    private func makeFixture(
        holdUpgrade: Bool = false, heldPath: String? = nil, joinFrame: String? = nil,
        reconnectDelays: [Duration] = [],
        socketReadyTimeout: Duration = .seconds(30), token: String? = "synthetic-token"
    ) async throws -> Fixture {
        let server = try SyncPlayWireServer(
            holdUpgrade: holdUpgrade, heldPath: heldPath, joinFrame: joinFrame)
        let port = try await server.start()
        let session = URLSession(configuration: .ephemeral)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let service = JellyfinSyncPlayService(
            http: JellyfinHTTPClient(
                server: Server(id: "s", name: "s", url: url), accessToken: token,
                userId: "user", deviceId: "device"),
            urlSession: session, reconnectDelays: reconnectDelays,
            keepAliveInterval: .seconds(60), sendKeepAlive: { _ in },
            socketReadyTimeout: socketReadyTimeout)
        addTeardownBlock {
            await service.shutdown()
            session.invalidateAndCancel()
            server.stop()
        }
        return Fixture(server: server, service: service)
    }

    private func assertSocketOpened(before path: String, in log: [String], line: UInt = #line) {
        guard let open = log.firstIndex(of: SyncPlayWireServer.socketOpen),
            let request = log.firstIndex(of: path)
        else { return XCTFail("missing entries: \(log)", line: line) }
        XCTAssertLessThan(open, request, "\(log)", line: line)
    }

    private func waitUntilWaiting(_ f: Fixture) async throws {
        try await f.server.waitForPendingUpgrade()
        try await waitUntil("the wait for the socket") { await f.service.socketReadyWait != nil }
    }

    private func thrownError(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<1000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SyncPlayWireServer.WireError.timeout(what)
    }
}
