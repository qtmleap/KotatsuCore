import XCTest
import os

@testable import KotatsuCore

/// Delivery of Play, Pause and Seek, and which join a refusal belongs to.
final class SyncPlayControlAndRefusalTests: XCTestCase {
    typealias Response = ScriptedHTTPServer.Response
    private typealias Send = @Sendable (any SyncPlayService) async throws -> Void
    static let noContent = Response(status: 204, body: Data())
    static let failure = Response(status: 500, body: Data())
    static let zeroId = "00000000-0000-0000-0000-000000000000"
    private static let controls: [(path: String, send: Send, request: Send)] = [
        (
            "/SyncPlay/Unpause", { try await $0.sendPlay() },
            { await $0.requestPlay(positionSeconds: 2) }
        ),
        (
            "/SyncPlay/Pause", { try await $0.sendPause() },
            { await $0.requestPause(positionSeconds: 2) }
        ),
        (
            "/SyncPlay/Seek", { try await $0.sendSeek(toSeconds: 2) },
            { await $0.requestSeek(positionSeconds: 2) }
        ),
    ]

    // MARK: - Controls

    func testControlsReturnOnceTheServerAccepted() async throws {
        let f = try await makeFixture()
        for control in Self.controls { try await control.send(f.service) }
        XCTAssertEqual(f.server.requests.map(\.path), Self.controls.map(\.path))
        let seek = try XCTUnwrap(f.server.requests.last)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: seek.body) as? [String: Any])
        XCTAssertEqual(body["PositionTicks"] as? Int, 20_000_000)
    }

    func testControlsThrowTheHTTPErrorThatTheRequestVariantsSwallow() async throws {
        for control in Self.controls {
            let f = try await makeFixture(control: Self.failure)
            let error = await thrownError { try await control.send(f.service) }
            guard case .server(500, _) = error as? JellyfinAPIError else {
                return XCTFail("\(control.path): got \(String(describing: error))")
            }
            try await control.request(f.service)
            XCTAssertEqual(f.server.requests.map(\.path), [control.path, control.path])
        }
    }

    func testControlsThrowWhenTheServerIsUnreachable() async throws {
        let f = try await makeFixture()
        f.server.stop()
        for control in Self.controls {
            let error = await thrownError { try await control.send(f.service) }
            guard case .transport = error as? JellyfinAPIError else {
                return XCTFail("\(control.path): got \(String(describing: error))")
            }
        }
    }

    func testCancelledControlsThrowCancellationError() async throws {
        for control in Self.controls {
            let f = try await makeFixture(control: Response(status: 204, body: Data(), delay: 60))
            let sending = Task { try await control.send(f.service) }
            try await waitForRequest(f, control.path)
            sending.cancel()
            let error = await thrownError { try await sending.value }
            XCTAssertTrue(
                error is CancellationError, "\(control.path): \(String(describing: error))")
        }
    }

    func testMockControlsFailAsScriptedAndThenSucceed() async throws {
        let mock = MockSyncPlayService()
        await mock.setControlHandler { control in
            if control != .seek(toSeconds: 2) { throw JellyfinAPIError.rateLimited }
        }
        for control in Self.controls.prefix(2) {
            let error = await thrownError { try await control.send(mock) }
            guard case .rateLimited = error as? JellyfinAPIError else {
                return XCTFail("\(control.path): got \(String(describing: error))")
            }
        }
        try await mock.sendSeek(toSeconds: 2)
        await mock.setControlHandler(nil)
        try await mock.sendPause()
        try await mock.sendPlay()

        let events = try await collect(mock.events, count: 3)
        XCTAssertEqual(
            events,
            [.seek(positionSeconds: 2), .pause(positionSeconds: 2), .play(positionSeconds: 2)],
            "a failed control must not reach the group")
    }

    /// Consumers seek to the position of a pause, so a stale one would rewind them.
    func testMockPauseReportsWhereThePlayingGroupIs() async throws {
        let mock = MockSyncPlayService()
        try await mock.setNewQueue(itemIds: ["i"], startPositionSeconds: 10)
        try await mock.sendReady(positionSeconds: 10, isPlaying: false, playlistItemId: nil)
        try await Task.sleep(for: .milliseconds(200))
        try await mock.sendPause()
        try await Task.sleep(for: .milliseconds(200))
        try await mock.sendPlay()

        let events = try await collect(mock.events, count: 3)
        guard case .pause(let paused) = events[1] else { return XCTFail("expected a pause") }
        XCTAssertGreaterThanOrEqual(paused, 10.2)
        XCTAssertEqual(events[2], .play(positionSeconds: paused), "a paused group stands still")
    }

    func testAConformerWithoutTheThrowingControlsStillGetsThem() async throws {
        let legacy = LegacySyncPlayService()
        for control in Self.controls { try await control.send(legacy) }
        let log = await legacy.log
        XCTAssertEqual(log, ["play", "pause", "seek 2.0"])
    }

    // MARK: - Refusals

    /// The frame may overtake the response to the join itself.
    func testRefusalBeforeTheJoinResponseIsThrown() async throws {
        let f = try await makeFixture(join: Response(status: 204, body: Data(), delay: 0.5))
        let joining = Task { try await f.service.joinGroup(id: "g1") }
        try await waitForRequest(f, "/SyncPlay/Join")
        await receive(f, "LibraryAccessDenied", "g1")
        let error = await thrownError { try await joining.value }
        XCTAssertEqual(
            error as? SyncPlayError, .joinRejected(groupId: "g1", reason: .accessDenied))
        await assertOutcome(f, nil, [])
    }

    /// `GroupJoined` answers this join, so the refusal was a late one of another.
    func testGroupJoinedAfterAStrayRefusalAcceptsTheJoin() async throws {
        let f = try await makeFixture(list: Self.list("g1", delay: 0.5))
        let joining = Task { try await f.service.joinGroup(id: "g1") }
        try await waitForRequest(f, "/SyncPlay/List")
        await receive(f, "GroupDoesNotExist", Self.zeroId)
        await receive(f, "GroupJoined", "g1", SyncPlayWireFrames.groupInfo(id: "g1", name: "N"))
        try await joining.value
        let current = await f.service.currentGroup
        XCTAssertEqual(current?.id, "g1")
    }

    func testRefusalOfASupersededJoinIsNotReported() async throws {
        let f = try await makeFixture(list: Self.list("g1", delay: 0.5))
        let joining = Task { try await f.service.joinGroup(id: "g1") }
        try await waitForRequest(f, "/SyncPlay/List")
        try await f.service.leaveGroup()
        await receive(f, "LibraryAccessDenied", "g1")
        try await joining.value
        await assertOutcome(f, nil, [.groupJoining(.unnamed("g1")), .disconnected])
    }

    /// A missing group is not named, so the refusal belongs to the join in flight
    /// and not to the provisional group of the join before it.
    func testUnscopedRefusalKeepsAnEarlierProvisionalGroupPollable() async throws {
        var response = Self.noContent
        let gate = ScriptedHTTPServer.Gate()
        response.gate = gate
        let f = try await makeFixture(joins: ["g2": response])
        try await f.service.joinGroup(id: "g1")
        let joining = Task { try await f.service.joinGroup(id: "g2") }
        try await waitForRequest(f, "/SyncPlay/Join", count: 2)
        await receive(f, "GroupDoesNotExist", Self.zeroId)
        gate.open()
        let error = await thrownError { try await joining.value }
        XCTAssertEqual(
            error as? SyncPlayError, .joinRejected(groupId: "g2", reason: .groupDoesNotExist))
        let provisional = await f.service.provisionalEpoch
        let epoch = await f.service.membershipEpoch
        XCTAssertEqual(provisional, epoch, "a poll can still end it")
        let group = SyncPlayGroup(id: "g1", name: "N")
        await assertOutcome(f, nil, pending: group, .joining(group))
    }

    /// One refusal is one failure: the rejoin throws it, so no event repeats it.
    func testRefusedRejoinOfAProvisionalGroupIsReportedOnce() async throws {
        let refusals: [(String, String, SyncPlayRejectionReason)] = [
            ("GroupDoesNotExist", Self.zeroId, .groupDoesNotExist),
            ("LibraryAccessDenied", "g1", .accessDenied),
        ]
        for (type, id, reason) in refusals {
            let f = try await makeFixture(list: Self.list("g1", delay: 0.5))
            try await f.service.joinGroup(id: "g1")
            let joining = Task { try await f.service.joinGroup(id: "g1") }
            try await waitForRequest(f, "/SyncPlay/List", count: 2)
            await receive(f, type, id)
            let error = await thrownError { try await joining.value }
            XCTAssertEqual(
                error as? SyncPlayError, .joinRejected(groupId: "g1", reason: reason), type)
            await assertOutcome(
                f, nil, .joining(SyncPlayGroup(id: "g1", name: "N")) + [.disconnected])
        }
    }

    // MARK: - Helpers

    struct Fixture {
        let server: ScriptedHTTPServer
        let service: JellyfinSyncPlayService
    }

    private actor LegacySyncPlayService: SyncPlayService {
        private(set) var log: [String] = []
        let currentGroup: SyncPlayGroup? = nil
        nonisolated let events = AsyncStream<SyncPlayEvent> { $0.finish() }
        func availableGroups() async throws -> [SyncPlayGroup] { [] }
        func createGroup(name: String) async throws -> SyncPlayGroup {
            throw JellyfinAPIError.notFound
        }
        func joinGroup(id: String) async throws {}
        func leaveGroup() async throws {}
        func requestPlay(positionSeconds: TimeInterval) async { log.append("play") }
        func requestPause(positionSeconds: TimeInterval) async { log.append("pause") }
        func requestSeek(positionSeconds: TimeInterval) async {
            log.append("seek \(positionSeconds)")
        }
        func setNewQueue(itemIds: [String], startPositionSeconds: TimeInterval) async throws {}
        func sendReady(
            positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
        ) async throws {}
        func notifyBuffering(
            positionSeconds: TimeInterval, isPlaying: Bool, playlistItemId: String?
        ) async {}
        func stopGroup() async {}
    }

    static func list(_ id: String, delay: TimeInterval = 0) -> Response {
        .json([SyncPlayWireFrames.groupInfo(id: id, name: "N")], delay: delay)
    }

    /// The socket's handshake stays unanswered, so it adds no events.
    func makeFixture(
        control: Response = noContent, join: Response = noContent,
        joins: [String: Response] = [:], list: Response = list("g1"), thenList: Response? = nil,
        resolutionTimeout: Duration = .seconds(60), confirmationTimeout: Duration = .seconds(60)
    ) async throws -> Fixture {
        let lists = OSAllocatedUnfairLock(initialState: [list, thenList ?? list])
        let server = try ScriptedHTTPServer { request in
            switch request.path.prefix(while: { $0 != "?" }) {
            case "/SyncPlay/List":
                return lists.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
            case "/SyncPlay/Join":
                let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
                return (body?["GroupId"] as? String).flatMap { joins[$0] } ?? join
            case "/SyncPlay/Leave": return Self.noContent
            case "/socket": return Response(status: 400, delay: 60)
            default: return control
            }
        }
        let port = try await server.start()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let session = URLSession(configuration: .ephemeral)
        let service = JellyfinSyncPlayService(
            http: JellyfinHTTPClient(
                server: Server(id: "s", name: "s", url: url), accessToken: "token",
                userId: "user", deviceId: "device"),
            urlSession: session, reconnectDelays: [], keepAliveInterval: .seconds(60),
            sendKeepAlive: { _ in }, socketReadyTimeout: .zero, groupJoinedGrace: .zero,
            joinResolutionTimeout: resolutionTimeout, joinConfirmationTimeout: confirmationTimeout)
        addTeardownBlock {
            await service.shutdown()
            session.invalidateAndCancel()
            server.stop()
        }
        return Fixture(server: server, service: service)
    }

    /// The first `count` events, or all until the stream ends. Throws rather than
    /// hangs when they do not arrive.
    func collect(
        _ stream: AsyncStream<SyncPlayEvent>, count: Int = .max, timeout: Duration = .seconds(10)
    ) async throws -> [SyncPlayEvent] {
        try await withThrowingTaskGroup(of: [SyncPlayEvent].self) { group in
            group.addTask {
                var events: [SyncPlayEvent] = []
                for await event in stream {
                    events.append(event)
                    if events.count == count { break }
                }
                return events
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw SyncPlayWireServer.WireError.timeout("stream events")
            }
            defer { group.cancelAll() }
            return try await group.next() ?? []
        }
    }

    func receive(
        _ f: Fixture, _ type: String, _ groupId: String, _ data: Any = ""
    ) async {
        let frame = SyncPlayWireFrames.groupUpdate(type: type, groupId: groupId, data: data)
        await f.service.handleSyncPlayGroupUpdate(data: Data(frame.utf8))
    }

    func waitForRequest(_ f: Fixture, _ path: String, count: Int = 1) async throws {
        for _ in 0..<1000 {
            if f.server.requests.filter({ $0.path.hasPrefix(path) }).count >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SyncPlayWireServer.WireError.timeout("\(path) \(count)")
    }

    func thrownError(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    /// The confirmed and pending group and every event; shutting down ends the stream.
    func assertOutcome(
        _ f: Fixture, _ group: SyncPlayGroup?, pending: SyncPlayGroup? = nil,
        _ expected: [SyncPlayEvent], line: UInt = #line
    ) async {
        let current = await f.service.currentGroup
        let joining = await f.service.pendingGroup
        let hasTimer = await f.service.confirmationTask != nil
        await f.service.shutdown()
        XCTAssertEqual(joining, pending, line: line)
        XCTAssertEqual(hasTimer, pending != nil, "only a pending join may expire", line: line)
        XCTAssertEqual(current, group, line: line)
        do {
            let events = try await collect(f.service.events)
            XCTAssertEqual(events, expected, line: line)
        } catch {
            XCTFail("\(error)", line: line)
        }
    }
}
