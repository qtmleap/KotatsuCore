import XCTest

@testable import KotatsuCore

/// The deadline of an accepted join holds whatever the group list or older
/// requests are doing.
extension SyncPlayControlAndRefusalTests {
    // MARK: - A slow list

    /// Uses the real timer: the list is never answered before it fires.
    func testAJoinTimesOutOnScheduleWhileTheListIsStillLoading() async throws {
        let gate = ScriptedHTTPServer.Gate()
        let f = try await makeFixture(
            list: Self.gated(Self.list("g1"), gate), confirmationTimeout: .milliseconds(100))
        let joining = Task { try await f.service.joinGroup(id: "g1") }
        let events = try await collect(f.service.events, count: 3)
        XCTAssertEqual(
            events,
            [.groupJoining(.unnamed("g1")), .joinTimedOut(groupId: "g1"), .disconnected])
        let isListing = await !f.service.pendingMembershipRequests.isEmpty
        XCTAssertTrue(isListing, "the join must not have returned yet")

        gate.open()
        try await joining.value
        // The late list neither revives the join nor arms another timer.
        await assertOutcome(f, nil, [])
    }

    func testATimeoutDuringTheListRestoresTheConfirmedMembership() async throws {
        let (f, joining, gate) = try await listingOverG0()
        await f.service.reachConfirmationDeadline()
        let state = await f.service.membershipState
        XCTAssertEqual(state, .joined(Self.g0))
        gate.open()
        try await joining.value
        await assertOutcome(f, Self.g0, Self.unnamedTimedOutOverG0)
    }

    /// The user has been told already, so the join does not throw it on top.
    func testARefusalAfterATimeoutDuringTheListIsNotReported() async throws {
        for (type, id) in [("GroupDoesNotExist", Self.zeroId), ("LibraryAccessDenied", "g1")] {
            let (f, joining, gate) = try await listingOverG0()
            await f.service.reachConfirmationDeadline()
            await receive(f, type, id)
            gate.open()
            let error = await thrownError { try await joining.value }
            XCTAssertNil(error, type)
            await assertOutcome(f, Self.g0, Self.unnamedTimedOutOverG0)
        }
    }

    /// The deadline counts from the accepted request, not from the list.
    func testTheListDoesNotExtendTheDeadline() async throws {
        let (f, joining, gate) = try await listingOverG0()
        let before = await f.service.confirmationDeadline
        gate.open()
        try await joining.value
        let after = await f.service.confirmationDeadline
        XCTAssertNotNil(before)
        XCTAssertEqual(before, after)
        await assertOutcome(f, Self.g0, pending: Self.g1, Self.joiningOverG0)
    }

    /// A member frame confirms the join even before the list arrived, so a refusal
    /// after it is about something else.
    func testAMemberFrameDuringTheListConfirmsTheJoin() async throws {
        let (f, joining, gate) = try await listingOverG0()
        await receive(f, "StateUpdate", "g1")
        await receive(f, "LibraryAccessDenied", "g1")
        gate.open()
        try await joining.value
        await assertOutcome(
            f, Self.g1,
            [
                .groupChanged(Self.g0), .groupJoining(.unnamed("g1")),
                .groupChanged(.unnamed("g1")), .groupChanged(Self.g1),
            ])
    }

    // MARK: - A list without the group

    /// The app polls right after joining, which must not hide the timeout either.
    func testAJoinTheListOmitsStillTimesOut() async throws {
        for isInG0 in [false, true] {
            for list: Response in [.json([]), Self.list("other")] {
                let f = try await makeFixture(list: list)
                if isInG0 { await receiveJoinedG0(f) }
                try await f.service.joinGroup(id: "g1")
                _ = try await f.service.availableGroups()
                let pending = await f.service.membershipState
                XCTAssertEqual(pending, .joining(.unnamed("g1")))

                await f.service.reachConfirmationDeadline()
                await assertOutcome(
                    f, isInG0 ? Self.g0 : nil,
                    isInG0
                        ? Self.unnamedTimedOutOverG0
                        : [
                            .groupJoining(.unnamed("g1")), .joinTimedOut(groupId: "g1"),
                            .disconnected,
                        ])
            }
        }
    }

    /// The user picked it from a list, so its name is known from the start.
    func testAPendingGroupIsDescribedByAnEarlierList() async throws {
        let f = try await makeFixture(thenList: .json([]))
        _ = try await f.service.availableGroups()
        try await f.service.joinGroup(id: "g1")
        await assertOutcome(f, nil, pending: Self.g1, [.groupJoining(Self.g1)])
    }

    // MARK: - Other requests

    /// "g1" is never answered, but "g2" has superseded it.
    func testASupersededJoinInFlightDoesNotHoldUpTheTimeout() async throws {
        let gate = ScriptedHTTPServer.Gate()
        let f = try await makeFixture(
            joins: ["g1": Self.gated(Self.noContent, gate)], list: Self.list("g2"))
        await receiveJoinedG0(f)
        let superseded = Task { try await f.service.joinGroup(id: "g1") }
        try await waitForRequest(f, "/SyncPlay/Join")
        try await f.service.joinGroup(id: "g2")
        await f.service.reachConfirmationDeadline()
        let state = await f.service.membershipState
        XCTAssertEqual(state, .joined(Self.g0))
        let inFlight = await f.service.pendingMembershipRequests.count
        XCTAssertEqual(inFlight, 1, "the older join must still be waiting")

        gate.open()
        try await superseded.value
        await assertOutcome(
            f, Self.g0,
            [.groupChanged(Self.g0)] + .joining(SyncPlayGroup(id: "g2", name: "N"))
                + [.joinTimedOut(groupId: "g2"), .groupChanged(Self.g0)])
    }

    /// `GroupJoined` of the join before it may be late. It does not settle this one.
    func testALateGroupJoinedOfAnOlderJoinLeavesTheNewerOnePending() async throws {
        let gate = ScriptedHTTPServer.Gate()
        let f = try await makeFixture(
            joins: ["g1": Self.gated(Self.noContent, gate)], list: .json([]))
        try await f.service.joinGroup(id: "g0")
        let joining = Task { try await f.service.joinGroup(id: "g1") }
        try await waitForRequest(f, "/SyncPlay/Join", count: 2)
        await receiveJoinedG0(f)
        gate.open()
        try await joining.value
        await f.service.reachConfirmationDeadline()
        await assertOutcome(
            f, Self.g0, [.groupJoining(.unnamed("g0"))] + Self.unnamedTimedOutOverG0)
    }

    /// Accepting "g2" superseded the pending "g1", so there is only "g0" to return to.
    func testARefusalDuringTheListOfANewerJoinRestoresTheConfirmedMembership() async throws {
        let gate = ScriptedHTTPServer.Gate()
        let f = try await confirmedThenProvisional(thenList: Self.gated(.json([]), gate))
        let joining = Task { try await f.service.joinGroup(id: "g2") }
        try await waitForRequest(f, "/SyncPlay/List", count: 2)
        await receive(f, "GroupDoesNotExist", Self.zeroId)
        gate.open()
        let error = await thrownError { try await joining.value }
        XCTAssertEqual(
            error as? SyncPlayError, .joinRejected(groupId: "g2", reason: .groupDoesNotExist))
        await assertOutcome(
            f, Self.g0,
            Self.joiningOverG0 + [.groupJoining(.unnamed("g2")), .groupChanged(Self.g0)])
    }

    // MARK: - Helpers

    private static let unnamedTimedOutOverG0: [SyncPlayEvent] = [
        .groupChanged(g0), .groupJoining(.unnamed("g1")), .joinTimedOut(groupId: "g1"),
        .groupChanged(g0),
    ]

    private static func gated(_ response: Response, _ gate: ScriptedHTTPServer.Gate) -> Response {
        var response = response
        response.gate = gate
        return response
    }

    /// "g0" is confirmed and the join of "g1" accepted, its list held back.
    private func listingOverG0() async throws -> (
        Fixture, Task<Void, any Error>, ScriptedHTTPServer.Gate
    ) {
        let gate = ScriptedHTTPServer.Gate()
        let f = try await makeFixture(list: Self.gated(Self.list("g1"), gate))
        await receiveJoinedG0(f)
        let joining = Task { try await f.service.joinGroup(id: "g1") }
        try await waitForRequest(f, "/SyncPlay/List")
        return (f, joining, gate)
    }

    private func receiveJoinedG0(_ f: Fixture) async {
        await receive(f, "GroupJoined", "g0", SyncPlayWireFrames.groupInfo(id: "g0", name: "N"))
    }
}
