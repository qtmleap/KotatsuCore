import XCTest

@testable import KotatsuCore

/// A join the server accepted stays accepted when the group list that should
/// describe the group cannot be read.
final class SyncPlayJoinResilienceTests: XCTestCase {
    private typealias Response = ScriptedHTTPServer.Response
    private static let failure = Response(status: 500, body: Data())
    private static let lateFailure = Response(status: 500, body: Data(), delay: 0.5)
    private static let zeroId = "00000000-0000-0000-0000-000000000000"
    private static let refusals: [(String, String, SyncPlayRejectionReason)] = [
        ("GroupDoesNotExist", zeroId, .groupDoesNotExist),
        ("LibraryAccessDenied", "g1", .accessDenied),
    ]
    private static let placeholder = SyncPlayGroup.unnamed("g1")
    private static let full = SyncPlayGroup(id: "g1", name: "Movie Night")

    // MARK: - Provisional membership

    func testJoinSurvivesAFailedListAndGroupJoinedCompletesIt() async throws {
        let f = try await makeFixture(lists: [Self.failure])
        try await f.service.joinGroup(id: "g1")
        let provisional = await f.service.membershipState
        XCTAssertEqual(provisional, .joining(Self.placeholder))
        let hasSocket = await f.service.socketTask != nil
        XCTAssertTrue(hasSocket, "GroupJoined can only arrive over the socket")

        await receive(
            f, "GroupJoined", "g1", SyncPlayWireFrames.groupInfo(id: "g1", name: "Movie Night"))
        await assertOutcome(
            f, Self.full, [.groupJoining(Self.placeholder), .groupChanged(Self.full)])
    }

    func testTheNextListDescribesAProvisionalGroupOnce() async throws {
        let f = try await makeFixture(lists: [Self.failure, Self.list("g1")])
        try await f.service.joinGroup(id: "g1")
        _ = try await f.service.availableGroups()
        _ = try await f.service.availableGroups()
        await assertOutcome(
            f, nil, pending: Self.full,
            [.groupJoining(Self.placeholder), .groupJoining(Self.full)])
    }

    func testAnotherFailedListKeepsTheProvisionalGroup() async throws {
        let f = try await makeFixture(lists: [Self.failure])
        try await f.service.joinGroup(id: "g1")
        do {
            _ = try await f.service.availableGroups()
            XCTFail("the list itself still reports its failure")
        } catch {}
        await assertOutcome(f, nil, pending: Self.placeholder, [.groupJoining(Self.placeholder)])
    }

    func testGroupJoinedDuringTheFailingListIsNotDowngraded() async throws {
        let f = try await makeFixture(lists: [Self.lateFailure])
        let joining = try await joinUntilListing(f)
        await receive(
            f, "GroupJoined", "g1", SyncPlayWireFrames.groupInfo(id: "g1", name: "Movie Night"))
        try await joining.value
        await assertOutcome(
            f, Self.full, [.groupJoining(Self.placeholder), .groupChanged(Self.full)])
    }

    func testCancellationAfterTheJoinTookEffectKeepsTheMembership() async throws {
        let f = try await makeFixture(lists: [Self.lateFailure])
        let joining = try await joinUntilListing(f)
        joining.cancel()
        try await joining.value
        await assertOutcome(f, nil, pending: Self.placeholder, [.groupJoining(Self.placeholder)])
    }

    func testARejectedJoinStillThrows() async throws {
        let f = try await makeFixture(lists: [Self.list("g1")], join: Self.failure)
        do {
            try await f.service.joinGroup(id: "g1")
            XCTFail("the server did not accept the join")
        } catch {}
        await assertOutcome(f, nil, [])
    }

    // MARK: - Joins refused after a 204

    /// Jellyfin answers 204 for a missing group and says so over the socket,
    /// with an all-zero id. The frame may come before or after the list fails.
    func testRefusalFrameNeverLeavesAProvisionalGroup() async throws {
        for (type, id, reason) in Self.refusals {
            let after = try await makeFixture(lists: [Self.failure])
            try await after.service.joinGroup(id: "g1")
            await receive(after, type, id, "")
            await assertOutcome(
                after, nil,
                [
                    .groupJoining(Self.placeholder), .joinRejected(groupId: "g1", reason: reason),
                    .disconnected,
                ])

            let before = try await makeFixture(lists: [Self.lateFailure])
            let joining = try await joinUntilListing(before)
            await receive(before, type, id, "")
            await assertRejected(joining, reason)
            // Thrown, so not reported by event as well.
            await assertOutcome(before, nil, [.groupJoining(Self.placeholder), .disconnected])
        }
    }

    /// The list is public, so it may name a group that has just refused us.
    func testRefusalDuringADelayedSuccessfulListIsNotOverwritten() async throws {
        for (type, id, reason) in Self.refusals {
            let f = try await makeFixture(lists: [Self.list("g1", delay: 0.5)])
            let joining = try await joinUntilListing(f)
            await receive(f, type, id, "")
            await assertRejected(joining, reason)
            await assertOutcome(f, nil, [.groupJoining(Self.placeholder), .disconnected])
        }
    }

    /// The server checks access before it leaves the previous group.
    func testRefusedJoinKeepsThePreviousMembership() async throws {
        let f = try await makeFixture(lists: [Self.list("g1", delay: 0.5)])
        await receive(
            f, "GroupJoined", "g0", SyncPlayWireFrames.groupInfo(id: "g0", name: "Movie Night"))
        let joining = try await joinUntilListing(f)
        await receive(f, "LibraryAccessDenied", "g1", "")
        await assertRejected(joining, .accessDenied)
        let previous = SyncPlayGroup(id: "g0", name: "Movie Night")
        await assertOutcome(
            f, previous,
            [.groupChanged(previous), .groupJoining(Self.placeholder), .groupChanged(previous)])
    }

    /// A late refusal of an earlier join says nothing about this one.
    func testRefusalOfAnotherGroupDoesNotSuppressTheJoin() async throws {
        let f = try await makeFixture(lists: [Self.list("g1", delay: 0.5)])
        let joining = try await joinUntilListing(f)
        await receive(f, "LibraryAccessDenied", "g2", "")
        try await joining.value
        await assertOutcome(f, nil, pending: Self.full, .joining(Self.full))
    }

    /// A poll can describe a provisional group, but not confirm our membership:
    /// the refusal may still be on its way.
    func testAPollDoesNotConfirmAProvisionalGroup() async throws {
        let f = try await makeFixture(lists: [Self.failure, Self.list("g1")])
        try await f.service.joinGroup(id: "g1")
        _ = try await f.service.availableGroups()
        _ = try await f.service.availableGroups()
        let isProvisional = await f.service.provisionalEpoch != nil
        XCTAssertTrue(isProvisional)

        await receive(f, "LibraryAccessDenied", "g1", "")
        await assertOutcome(
            f, nil,
            [
                .groupJoining(Self.placeholder), .groupJoining(Self.full),
                .joinRejected(groupId: "g1", reason: .accessDenied), .disconnected,
            ])
    }

    /// Only members receive these, so they confirm a join whose `GroupJoined`
    /// was missed. Without the group's id they prove nothing.
    func testAMemberFrameConfirmsAProvisionalGroup() async throws {
        for (scope, isConfirmed) in [("g1", true), ("g2", false), ("", false)] {
            let f = try await makeFixture(lists: [Self.failure, Self.list("other")])
            try await f.service.joinGroup(id: "g1")
            await receive(f, "StateUpdate", scope, ["State": "Idle", "Reason": "Ready"])
            _ = try await f.service.availableGroups()
            let current = await f.service.currentGroup
            XCTAssertEqual(current?.id, isConfirmed ? "g1" : nil, scope)
        }
    }

    func testAListWithoutTheGroupLeavesTheJoinPending() async throws {
        let f = try await makeFixture(lists: [Self.failure, Self.list("other")])
        try await f.service.joinGroup(id: "g1")
        _ = try await f.service.availableGroups()
        await assertOutcome(f, nil, pending: Self.placeholder, [.groupJoining(Self.placeholder)])
    }

    /// The list is public, so naming the group does not confirm the join: the
    /// refusal may arrive after it.
    func testALateRefusalAfterASuccessfulListEndsTheMembership() async throws {
        for (type, id, reason) in Self.refusals {
            let f = try await makeFixture(lists: [Self.list("g1")])
            try await f.service.joinGroup(id: "g1")
            let joined = await f.service.membershipState
            XCTAssertEqual(joined, .joining(Self.full), type)
            await receive(f, type, id, "")
            await assertOutcome(
                f, nil,
                .joining(Self.full)
                    + [.joinRejected(groupId: "g1", reason: reason), .disconnected])
        }
    }

    func testAConfirmedMembershipIgnoresAccessDeniedAndListOmissions() async throws {
        let f = try await makeFixture(lists: [Self.list("g1"), Self.list("other")])
        try await f.service.joinGroup(id: "g1")
        await receiveGroupJoined(f)
        await receive(f, "LibraryAccessDenied", "g1", "")
        _ = try await f.service.availableGroups()
        await assertOutcome(f, Self.full, .joining(Self.full) + [.groupChanged(Self.full)])
    }

    /// The list must not put a membership back in doubt that was confirmed
    /// while it was loading.
    func testGroupJoinedDuringASuccessfulListStaysConfirmed() async throws {
        let f = try await makeFixture(lists: [Self.list("g1", delay: 0.5)])
        let joining = try await joinUntilListing(f)
        await receiveGroupJoined(f)
        try await joining.value
        await receive(f, "LibraryAccessDenied", "g1", "")
        await assertOutcome(
            f, Self.full,
            [.groupJoining(Self.placeholder), .groupChanged(Self.full), .groupChanged(Self.full)])
    }

    /// Rejoining changes nothing about whether the server confirmed us before.
    func testRejoiningKeepsWhetherTheMembershipIsConfirmed() async throws {
        for isConfirmed in [true, false] {
            let f = try await makeFixture(lists: [Self.list("g1")])
            try await f.service.joinGroup(id: "g1")
            if isConfirmed { await receiveGroupJoined(f) }
            try await f.service.joinGroup(id: "g1")
            await receive(f, "LibraryAccessDenied", "g1", "")
            let current = await f.service.currentGroup
            XCTAssertEqual(current, isConfirmed ? Self.full : nil)
        }
    }

    // MARK: - Superseded joins

    func testLeaveDuringTheFailingListWins() async throws {
        let f = try await makeFixture(lists: [Self.lateFailure])
        let joining = try await joinUntilListing(f)
        try await f.service.leaveGroup()
        try await joining.value
        await assertOutcome(f, nil, [.groupJoining(Self.placeholder), .disconnected])
    }

    func testNewerJoinIsNotOverwrittenByAnOlderFailingList() async throws {
        let f = try await makeFixture(lists: [Self.lateFailure, Self.list("g2")])
        let joining = try await joinUntilListing(f)
        try await f.service.joinGroup(id: "g2")
        try await joining.value
        let newer = SyncPlayGroup(id: "g2", name: "Movie Night")
        await assertOutcome(
            f, nil, pending: newer, [.groupJoining(Self.placeholder)] + .joining(newer))
    }

    /// The server moved us on after this join, and said so before the list failed.
    func testNewerGroupJoinedIsNotOverwrittenByAProvisionalGroup() async throws {
        let f = try await makeFixture(lists: [Self.lateFailure])
        let joining = try await joinUntilListing(f)
        await receive(
            f, "GroupJoined", "g2", SyncPlayWireFrames.groupInfo(id: "g2", name: "Movie Night"))
        try await joining.value
        let newer = SyncPlayGroup(id: "g2", name: "Movie Night")
        await assertOutcome(f, newer, [.groupJoining(Self.placeholder), .groupChanged(newer)])
    }

    /// A poll that started while the group was provisional must not touch the
    /// membership that replaced it.
    func testAnOldPollCannotEndANewerMembership() async throws {
        let f = try await makeFixture(lists: [
            Self.failure, .json([Any](), delay: 0.5), Self.list("g2"),
        ])
        try await f.service.joinGroup(id: "g1")
        let polling = Task { try await f.service.availableGroups() }
        try await waitForLists(f, 2)
        try await f.service.joinGroup(id: "g2")
        _ = try await polling.value
        let newer = SyncPlayGroup(id: "g2", name: "Movie Night")
        await assertOutcome(
            f, nil, pending: newer, [.groupJoining(Self.placeholder)] + .joining(newer))
    }

    // MARK: - Helpers

    private struct Fixture {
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

    private static func list(_ id: String, delay: TimeInterval = 0) -> Response {
        .json([SyncPlayWireFrames.groupInfo(id: id, name: "Movie Night")], delay: delay)
    }

    /// The socket's handshake stays unanswered, so it adds no events.
    private func makeFixture(
        lists: [Response], join: Response = Response(status: 204, body: Data())
    ) async throws -> Fixture {
        let lists = Script(lists)
        let server = try ScriptedHTTPServer { request in
            switch request.path.prefix(while: { $0 != "?" }) {
            case "/SyncPlay/List": return lists.next()
            case "/SyncPlay/Join": return join
            case "/socket": return Response(status: 400, delay: 60)
            default: return Response(status: 204, body: Data())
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
            sendKeepAlive: { _ in }, socketReadyTimeout: .zero)
        addTeardownBlock {
            await service.shutdown()
            session.invalidateAndCancel()
            server.stop()
        }
        return Fixture(server: server, service: service)
    }

    private func receive(_ f: Fixture, _ type: String, _ groupId: String, _ data: Any) async {
        let frame = SyncPlayWireFrames.groupUpdate(type: type, groupId: groupId, data: data)
        await f.service.handleSyncPlayGroupUpdate(data: Data(frame.utf8))
    }

    private func receiveGroupJoined(_ f: Fixture) async {
        await receive(
            f, "GroupJoined", "g1", SyncPlayWireFrames.groupInfo(id: "g1", name: "Movie Night"))
    }

    /// Returns once the join of "g1" took effect and awaits the list.
    private func joinUntilListing(_ f: Fixture) async throws -> Task<Void, any Error> {
        let joining = Task { try await f.service.joinGroup(id: "g1") }
        try await waitForLists(f, 1)
        return joining
    }

    private func waitForLists(_ f: Fixture, _ count: Int) async throws {
        for _ in 0..<1000 {
            let lists = f.server.requests.filter { $0.path.hasPrefix("/SyncPlay/List") }
            if lists.count >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SyncPlayWireServer.WireError.timeout("list request \(count)")
    }

    private func assertRejected(
        _ joining: Task<Void, any Error>, _ reason: SyncPlayRejectionReason, line: UInt = #line
    ) async {
        do {
            try await joining.value
            XCTFail("a refused join must not look like success", line: line)
        } catch {
            XCTAssertEqual(
                error as? SyncPlayError, .joinRejected(groupId: "g1", reason: reason), line: line)
        }
    }

    /// The confirmed and pending group and every event; shutting down ends the stream.
    private func assertOutcome(
        _ f: Fixture, _ group: SyncPlayGroup?, pending: SyncPlayGroup? = nil,
        _ expected: [SyncPlayEvent], line: UInt = #line
    ) async {
        let current = await f.service.currentGroup
        let joining = await f.service.pendingGroup
        let hasTimer = await f.service.confirmationTask != nil
        await f.service.shutdown()
        XCTAssertEqual(joining, pending, line: line)
        XCTAssertEqual(hasTimer, pending != nil, "only a pending join may expire", line: line)
        var events: [SyncPlayEvent] = []
        for await event in f.service.events { events.append(event) }
        XCTAssertEqual(current, group, line: line)
        XCTAssertEqual(events, expected, line: line)
    }
}
