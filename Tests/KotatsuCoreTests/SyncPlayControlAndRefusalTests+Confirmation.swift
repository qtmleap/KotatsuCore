import XCTest

@testable import KotatsuCore

/// A join is pending until the server confirms it, and only for a bounded time.
extension SyncPlayControlAndRefusalTests {
    // MARK: - Pending

    func testAJoinIsPendingUntilGroupJoined() async throws {
        let f = try await makeFixture()
        try await f.service.joinGroup(id: "g1")
        let pending = await f.service.membershipState
        XCTAssertEqual(pending, .joining(Self.g1))
        let unconfirmed = await f.service.currentGroup
        XCTAssertNil(unconfirmed)
        let armed = await f.service.confirmationTask
        let timer = try XCTUnwrap(armed)

        await receiveGroupJoined(f, "g1")
        let confirmed = await f.service.membershipState
        XCTAssertEqual(confirmed, .joined(Self.g1))
        XCTAssertTrue(timer.isCancelled)
        await assertOutcome(f, Self.g1, .joining(Self.g1) + [.groupChanged(Self.g1)])
    }

    /// Until then the server has not moved us, so its frames still concern us.
    func testTheConfirmedGroupStaysCurrentWhileJoiningAnother() async throws {
        let f = try await confirmedThenProvisional()
        let current = await f.service.currentGroup
        XCTAssertEqual(current, Self.g0)
        for groupId in ["g2", "g0"] {
            await receive(f, "UserJoined", groupId, "alice")
        }
        let alice = SyncPlayParticipant(id: "alice", userName: "alice", isOnline: true)
        await assertOutcome(
            f, Self.g0, pending: Self.g1,
            Self.joiningOverG0 + [.participantJoined(alice)])
    }

    // MARK: - Timeout

    func testAnUnconfirmedJoinTimesOut() async throws {
        let f = try await makeFixture(
            list: .json([]), confirmationTimeout: .milliseconds(100))
        try await f.service.joinGroup(id: "g1")
        let events = try await collect(f.service.events, count: 3)
        XCTAssertEqual(
            events,
            [.groupJoining(.unnamed("g1")), .joinTimedOut(groupId: "g1"), .disconnected])
        await assertOutcome(f, nil, [])
    }

    func testATimeoutRestoresTheConfirmedMembership() async throws {
        let f = try await confirmedThenProvisional()
        await f.service.reachConfirmationDeadline()
        let state = await f.service.membershipState
        XCTAssertEqual(state, .joined(Self.g0))
        await assertOutcome(f, Self.g0, Self.timedOutOverG0)
    }

    /// The app polls more often than a join times out.
    func testAPollDoesNotExtendTheDeadline() async throws {
        let f = try await makeFixture(thenList: Self.renamedList)
        try await f.service.joinGroup(id: "g1")
        let before = await f.service.confirmationDeadline
        _ = try await f.service.availableGroups()
        let after = await f.service.confirmationDeadline
        XCTAssertNotNil(before)
        XCTAssertEqual(before, after)
        let renamed = SyncPlayGroup(id: "g1", name: "Renamed")
        await assertOutcome(
            f, nil, pending: renamed, .joining(Self.g1) + [.groupJoining(renamed)])
    }

    func testRejoiningAPendingGroupExtendsTheDeadline() async throws {
        let f = try await makeFixture()
        try await f.service.joinGroup(id: "g1")
        let before = try await deadline(f)
        try await f.service.joinGroup(id: "g1")
        let after = try await deadline(f)
        XCTAssertGreaterThan(after, before)
    }

    /// The user has already been told that the join failed.
    func testARefusalAfterTheTimeoutIsNotReported() async throws {
        for (type, id) in [("GroupDoesNotExist", Self.zeroId), ("LibraryAccessDenied", "g1")] {
            let f = try await confirmedThenProvisional()
            await f.service.reachConfirmationDeadline()
            await receive(f, type, id)
            await assertOutcome(f, Self.g0, Self.timedOutOverG0)

            let alone = try await makeFixture()
            try await alone.service.joinGroup(id: "g1")
            await alone.service.reachConfirmationDeadline()
            await receive(alone, type, id)
            await assertOutcome(
                alone, nil,
                .joining(Self.g1) + [.joinTimedOut(groupId: "g1"), .disconnected])
        }
    }

    /// The server decides, however late it says so.
    func testAConfirmationAfterTheTimeoutStillCounts() async throws {
        let f = try await confirmedThenProvisional()
        await f.service.reachConfirmationDeadline()
        await receiveGroupJoined(f, "g1")
        await assertOutcome(f, Self.g1, Self.timedOutOverG0 + [.groupChanged(Self.g1)])
    }

    // MARK: - Cancelling the timer

    func testASettledJoinCannotTimeOut() async throws {
        typealias Settle = (Fixture) async throws -> Void
        let cases: [(String, SyncPlayMembershipState, Settle)] = [
            ("member frame", .joined(Self.g1), { await self.receive($0, "StateUpdate", "g1") }),
            ("refusal", .joined(Self.g0), { await self.receive($0, "LibraryAccessDenied", "g1") }),
            ("leave", .none, { try await $0.service.leaveGroup() }),
            ("disconnect", .joined(Self.g0), { await $0.service.disconnect() }),
            ("shutdown", .none, { await $0.service.shutdown() }),
            ("create", .none, { _ = try? await $0.service.createGroup(name: "X") }),
        ]
        for (name, expected, settle) in cases {
            let f = try await confirmedThenProvisional()
            let armed = await f.service.confirmationTask
            let timer = try XCTUnwrap(armed, name)
            try await settle(f)
            XCTAssertTrue(timer.isCancelled, name)
            let current = await f.service.confirmationTask
            XCTAssertNil(current, name)
            let state = await f.service.membershipState
            XCTAssertEqual(state, expected, name)
            await f.service.shutdown()
            let events = try await collect(f.service.events)
            XCTAssertFalse(events.contains(.joinTimedOut(groupId: "g1")), name)
        }
    }

    /// The newer join decides: it replaces the pending one, or leaves it overdue.
    func testATimeoutWaitsForANewerJoinInFlight() async throws {
        let g2 = SyncPlayGroup(id: "g2", name: "N")
        for isAccepted in [true, false] {
            let gate = ScriptedHTTPServer.Gate()
            var response = isAccepted ? Self.noContent : Self.failure
            response.gate = gate
            let f = try await makeFixture(joins: ["g2": response], thenList: Self.list("g2"))
            try await f.service.joinGroup(id: "g1")
            let joining = Task { try await f.service.joinGroup(id: "g2") }
            try await waitForRequest(f, "/SyncPlay/Join", count: 2)
            await f.service.reachConfirmationDeadline()
            let meanwhile = await f.service.membershipState
            XCTAssertEqual(meanwhile, .joining(Self.g1))

            gate.open()
            let error = await thrownError { try await joining.value }
            XCTAssertEqual(error == nil, isAccepted)
            await assertOutcome(
                f, nil, pending: isAccepted ? g2 : nil,
                .joining(Self.g1)
                    + (isAccepted
                        ? .joining(g2) : [.joinTimedOut(groupId: "g1"), .disconnected]))
        }
    }

    // MARK: - Mock

    func testTheMockCanHoldAJoin() async throws {
        let mock = MockSyncPlayService()
        await mock.setHoldsJoins(true)
        let groups = SampleData.syncPlayGroups
        try await mock.joinGroup(id: groups[0].id)
        let pending = await mock.membershipState
        XCTAssertEqual(pending, .joining(groups[0]))
        let current = await mock.currentGroup
        XCTAssertNil(current)
        await mock.timeOutPendingJoin()
        try await mock.joinGroup(id: groups[0].id)
        await mock.confirmPendingJoin()
        let joined = await mock.membershipState
        XCTAssertEqual(joined, .joined(groups[0]))
        let events = try await collect(mock.events, count: 5)
        XCTAssertEqual(
            events,
            [
                .groupJoining(groups[0]), .joinTimedOut(groupId: groups[0].id), .disconnected,
                .groupJoining(groups[0]), .groupChanged(groups[0]),
            ])
    }

    // MARK: - Helpers

    private static let timedOutOverG0 =
        joiningOverG0 + [.joinTimedOut(groupId: "g1"), .groupChanged(g0)]
    private static let renamedList: ScriptedHTTPServer.Response = .json([
        SyncPlayWireFrames.groupInfo(id: "g1", name: "Renamed")
    ])

    private func receiveGroupJoined(_ f: Fixture, _ id: String) async {
        await receive(f, "GroupJoined", id, SyncPlayWireFrames.groupInfo(id: id, name: "N"))
    }

    private func deadline(_ f: Fixture) async throws -> ContinuousClock.Instant {
        let deadline = await f.service.confirmationDeadline
        return try XCTUnwrap(deadline)
    }
}

extension JellyfinSyncPlayService {
    /// Runs the timer as if the time was up, and returns once it is done.
    func reachConfirmationDeadline() async {
        confirmationDeadline = .now
        await confirmationTask?.value
    }
}
