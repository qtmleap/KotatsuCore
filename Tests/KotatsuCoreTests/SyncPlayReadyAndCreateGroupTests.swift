import XCTest

@testable import KotatsuCore

/// Delivery of Ready reports, and which group a creation answered with an empty
/// 204 is allowed to claim.
final class SyncPlayReadyAndCreateGroupTests: XCTestCase {
    typealias Response = ScriptedHTTPServer.Response
    static let noContent = Response(status: 204, body: Data())
    static let failure = Response(status: 500, body: Data())

    // MARK: - Ready

    func testSendReadyReturnsOnceTheServerAccepted() async throws {
        let f = try await makeFixture()
        try await f.service.sendReady(positionSeconds: 1.5, isPlaying: false, playlistItemId: "p")
        let request = try XCTUnwrap(f.server.requests.first)
        XCTAssertEqual(request.path, "/SyncPlay/Ready")
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(body["PositionTicks"] as? Int, 15_000_000)
        XCTAssertEqual(body["PlaylistItemId"] as? String, "p")
        XCTAssertEqual(body["IsPlaying"] as? Bool, false)
        XCTAssertNotNil(body["When"])
    }

    func testSendReadyThrowsTheHTTPErrorThatNotifyReadySwallows() async throws {
        let f = try await makeFixture(ready: Self.failure)
        let error = await thrownError {
            try await f.service.sendReady(positionSeconds: 0, isPlaying: false, playlistItemId: "p")
        }
        guard case .server(500, _) = error as? JellyfinAPIError else {
            return XCTFail("expected HTTP 500, got \(String(describing: error))")
        }
        await f.service.notifyReady(positionSeconds: 0, isPlaying: false, playlistItemId: "p")
        XCTAssertEqual(f.server.requests.map(\.path), ["/SyncPlay/Ready", "/SyncPlay/Ready"])
    }

    func testSendReadyThrowsWhenTheServerIsUnreachable() async throws {
        let f = try await makeFixture()
        f.server.stop()
        let error = await thrownError {
            try await f.service.sendReady(positionSeconds: 0, isPlaying: false, playlistItemId: "p")
        }
        guard case .transport = error as? JellyfinAPIError else {
            return XCTFail("expected a transport error, got \(String(describing: error))")
        }
    }

    func testCancelledSendReadyThrowsCancellationError() async throws {
        let f = try await makeFixture(ready: Response(status: 204, body: Data(), delay: 60))
        let sending = Task {
            try await f.service.sendReady(positionSeconds: 0, isPlaying: false, playlistItemId: "p")
        }
        try await waitUntil("Ready request") { !f.server.requests.isEmpty }
        sending.cancel()
        let error = await thrownError { try await sending.value }
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    }

    func testMockFailsExactlyTheNextReady() async throws {
        let mock = MockSyncPlayService()
        let service: any SyncPlayService = mock
        try await service.sendReady(positionSeconds: 0, isPlaying: false, playlistItemId: nil)
        await mock.setNextReadyError(JellyfinAPIError.rateLimited)
        let error = await thrownError {
            try await service.sendReady(positionSeconds: 0, isPlaying: false, playlistItemId: nil)
        }
        guard case .rateLimited = error as? JellyfinAPIError else {
            return XCTFail("expected the injected error, got \(String(describing: error))")
        }
        try await service.sendReady(positionSeconds: 0, isPlaying: false, playlistItemId: nil)
    }

    // MARK: - Creation identified by the list

    /// Another member's group shows up first; only the name tells them apart.
    func testCreateWithoutBodyPicksTheNewGroupWithTheRequestedName() async throws {
        let f = try await makeFixture(lists: [
            .json([Self.info("old", "Movie Night")]),
            .json([
                Self.info("old", "Movie Night"), Self.info("other", "Someone else"),
                Self.info("mine", " movie night "),
            ]),
        ])
        let group = try await f.service.createGroup(name: "Movie Night")
        XCTAssertEqual(group.id, "mine")
        let (current, events) = await outcome(f)
        XCTAssertEqual(current, group)
        XCTAssertEqual(events, [.groupChanged(group)])
    }

    func testCreateWithBodyDoesNotNeedTheList() async throws {
        let f = try await makeFixture(
            lists: [Self.failure], new: .json(Self.info("mine", "Movie Night")))
        let group = try await f.service.createGroup(name: "Movie Night")
        XCTAssertEqual(group.id, "mine")
        let (current, events) = await outcome(f)
        XCTAssertEqual(current, group)
        XCTAssertEqual(events, [.groupChanged(group)])
    }

    // MARK: - Creation identified by GroupJoined

    func testGroupJoinedDuringTheRequestIdentifiesTheGroup() async throws {
        let f = try await makeFixture(
            lists: [Self.failure], new: Response(status: 204, body: Data(), delay: 0.5))
        await f.service.ensureSocketConnected()
        async let creating = f.service.createGroup(name: "Movie Night")
        try await waitUntil("creation request") {
            f.server.requests.contains { $0.path == "/SyncPlay/New" }
        }
        await join(f, "mine", "Movie Night")
        let group = try await creating
        XCTAssertEqual(group.id, "mine")
        let (current, events) = await outcome(f)
        XCTAssertEqual(current, group)
        XCTAssertEqual(events, [.groupChanged(group)], "published once, not by both paths")
    }

    func testGroupJoinedAfterTheResponseResolvesAnAmbiguousList() async throws {
        let f = try await makeFixture(lists: Self.ambiguousLists)
        await f.service.ensureSocketConnected()
        async let creating = f.service.createGroup(name: "Movie Night")
        try await waitUntilWaitingForGroupJoined(f)
        await join(f, "new-2", "Movie Night")
        let group = try await creating
        XCTAssertEqual(group.id, "new-2")
        let (current, events) = await outcome(f)
        XCTAssertEqual(current, group)
        XCTAssertEqual(events, [.groupChanged(group)])
    }

    // MARK: - Unidentified creation

    func testFailedPriorListNeverClaimsAnExistingGroup() async throws {
        let f = try await makeFixture(
            lists: [Self.failure, .json([Self.info("old", "Movie Night")])], grace: .zero)
        await assertCreationFails(f)
        let (current, events) = await outcome(f)
        XCTAssertNil(current)
        XCTAssertEqual(events, [])
    }

    func testFailedPriorListStillFailsWhenNoGroupJoinedArrivesInTime() async throws {
        let f = try await makeFixture(
            lists: [Self.failure, .json([Self.info("old", "Movie Night")])],
            grace: .milliseconds(50))
        await f.service.ensureSocketConnected()
        await assertCreationFails(f)
        let (current, events) = await outcome(f)
        XCTAssertNil(current)
        XCTAssertEqual(events, [])
    }

    /// The server left the previous group to create the new one, so keeping it
    /// would be a false membership as well.
    func testAmbiguousListFailsAndDropsThePreviousGroup() async throws {
        let f = try await makeFixture(lists: Self.ambiguousLists, grace: .zero)
        await join(f, "old", "Previous")
        await assertCreationFails(f)
        let (current, events) = await outcome(f)
        XCTAssertNil(current)
        XCTAssertEqual(
            events, [.groupChanged(SyncPlayGroup(id: "old", name: "Previous")), .disconnected])
    }

    /// The creation itself succeeded, so its failure must not look retryable.
    func testFailedListAfterCreationIsNotReportedAsTransient() async throws {
        let f = try await makeFixture(lists: [.json([]), Self.failure], grace: .zero)
        await assertCreationFails(f)
        let (current, events) = await outcome(f)
        XCTAssertNil(current)
        XCTAssertEqual(events, [])
    }

    func testNewGroupWithAnotherNameIsNotClaimed() async throws {
        let f = try await makeFixture(
            lists: [.json([]), .json([Self.info("other", "Someone else")])], grace: .zero)
        await assertCreationFails(f)
        let (current, events) = await outcome(f)
        XCTAssertNil(current)
        XCTAssertEqual(events, [])
    }

    /// Late confirmations of an earlier join: a known group, then another name.
    func testUnrelatedGroupJoinedDoesNotSatisfyTheCreation() async throws {
        let f = try await makeFixture(
            lists: [.json([Self.info("old", "Movie Night")])], grace: .seconds(600))
        await f.service.ensureSocketConnected()
        let creating = Task { try await f.service.createGroup(name: "Movie Night") }
        try await waitUntilWaitingForGroupJoined(f)
        await join(f, "old", "Movie Night")
        await join(f, "other", "Someone else")
        let grace = await f.service.pendingCreation?.graceTask
        XCTAssertEqual(grace?.isCancelled, false, "neither frame may end the wait")
        grace?.cancel()  // stands in for the grace period running out
        let error = await thrownError { _ = try await creating.value }
        XCTAssertTrue(error is JellyfinAPIError, "\(String(describing: error))")
        let (current, events) = await outcome(f)
        XCTAssertNil(current)
        XCTAssertEqual(events.last, .disconnected)
    }

    func testCancellationAndShutdownEndTheWait() async throws {
        for cancels in [true, false] {
            let f = try await makeFixture(lists: [Self.failure], grace: .seconds(600))
            await f.service.ensureSocketConnected()
            let creating = Task { try await f.service.createGroup(name: "Movie Night") }
            try await waitUntilWaitingForGroupJoined(f)
            if cancels { creating.cancel() } else { await f.service.shutdown() }
            let error = await thrownError { _ = try await creating.value }
            XCTAssertNotNil(error)
            XCTAssertEqual(error is CancellationError, cancels)
            let (current, events) = await outcome(f)
            XCTAssertNil(current)
            XCTAssertEqual(events, [])
        }
    }

    // MARK: - Creation superseded by a newer membership change

    /// The list names the created group only after the user joined another one.
    func testJoinWhileCreationIsIdentifiedByTheListWins() async throws {
        let f = try await makeFixture(lists: Self.slowlyIdentifiedLists)
        let creating = try await createUntilIdentifying(f)
        try await f.service.joinGroup(id: "target")
        let created = try await creating.value
        XCTAssertEqual(created.id, "mine")
        let (current, events) = await outcome(f)
        XCTAssertNil(current, "joining, not confirmed")
        XCTAssertEqual(events, .joining(SyncPlayGroup(id: "target", name: "Target")))
    }

    func testLeaveWhileCreationIsIdentifiedByTheListWins() async throws {
        let f = try await makeFixture(lists: Self.slowlyIdentifiedLists)
        let creating = try await createUntilIdentifying(f)
        try await f.service.leaveGroup()
        _ = try await creating.value
        let (current, events) = await outcome(f)
        XCTAssertNil(current)
        XCTAssertEqual(events, [.disconnected], "the left group must not come back")
    }

    // MARK: - Helpers

    struct Fixture {
        let server: ScriptedHTTPServer
        let service: JellyfinSyncPlayService
    }

    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var responses: [Response]
        init(_ responses: [Response]) { self.responses = responses }
        /// The last response repeats.
        func next() -> Response {
            lock.withLock { responses.count > 1 ? responses.removeFirst() : responses[0] }
        }
    }

    static func info(_ id: String, _ name: String) -> [String: Any] {
        SyncPlayWireFrames.groupInfo(id: id, name: name)
    }

    static var ambiguousLists: [Response] {
        [
            .json([info("old", "Previous")]),
            .json([
                info("old", "Previous"), info("new-1", "Movie Night"), info("new-2", "Movie Night"),
            ]),
        ]
    }

    /// The list that identifies the creation arrives late; a join reads the third.
    static var slowlyIdentifiedLists: [Response] {
        [
            .json([]), .json([info("mine", "Movie Night")], delay: 0.5),
            .json([info("mine", "Movie Night"), info("target", "Target")]),
        ]
    }

    func createUntilIdentifying(
        _ f: Fixture
    ) async throws -> Task<SyncPlayGroup, any Error> {
        let creating = Task { try await f.service.createGroup(name: "Movie Night") }
        try await waitUntil("identifying list") {
            f.server.requests.filter { $0.path.hasPrefix("/SyncPlay/List") }.count == 2
        }
        return creating
    }

    /// No socket is opened by the fixture. Once one is, its handshake stays
    /// unanswered, so it is allocated without producing events of its own.
    func makeFixture(
        lists: [Response] = [.json([])], new: Response = noContent, ready: Response = noContent,
        join: Response = noContent, leave: Response = noContent, grace: Duration = .seconds(30)
    ) async throws -> Fixture {
        let lists = Script(lists)
        let server = try ScriptedHTTPServer { request in
            switch request.path.prefix(while: { $0 != "?" }) {
            case "/SyncPlay/List": return lists.next()
            case "/SyncPlay/New": return new
            case "/SyncPlay/Ready": return ready
            case "/SyncPlay/Join": return join
            case "/SyncPlay/Leave": return leave
            case "/socket": return Response(status: 400, delay: 60)
            default: return Self.noContent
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
            sendKeepAlive: { _ in }, socketReadyTimeout: .zero, groupJoinedGrace: grace)
        addTeardownBlock {
            await service.shutdown()
            session.invalidateAndCancel()
            server.stop()
        }
        return Fixture(server: server, service: service)
    }

    func join(_ f: Fixture, _ id: String, _ name: String) async {
        let frame = SyncPlayWireFrames.groupUpdate(
            type: "GroupJoined", groupId: id, data: Self.info(id, name))
        await f.service.handleSyncPlayGroupUpdate(data: Data(frame.utf8))
    }

    /// The final membership and every event; shutting down ends the stream.
    func outcome(_ f: Fixture) async -> (SyncPlayGroup?, [SyncPlayEvent]) {
        let current = await f.service.currentGroup
        await f.service.shutdown()
        var events: [SyncPlayEvent] = []
        for await event in f.service.events { events.append(event) }
        return (current, events)
    }

    func assertCreationFails(_ f: Fixture, line: UInt = #line) async {
        let error = await thrownError { _ = try await f.service.createGroup(name: "Movie Night") }
        guard case .decoding = error as? JellyfinAPIError else {
            return XCTFail(
                "expected an unidentified group, got \(String(describing: error))", line: line)
        }
        XCTAssertTrue(f.server.requests.contains { $0.path == "/SyncPlay/New" }, line: line)
    }

    func thrownError(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    func waitUntilWaitingForGroupJoined(_ f: Fixture) async throws {
        try await waitUntil("creation waiting for GroupJoined") {
            await f.service.pendingCreation?.graceTask != nil
        }
    }

    func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<1000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SyncPlayWireServer.WireError.timeout(what)
    }
}

extension ScriptedHTTPServer.Response {
    static func json(_ object: Any, delay: TimeInterval) -> Self {
        var response = json(object)
        response.delay = delay
        return response
    }
}
