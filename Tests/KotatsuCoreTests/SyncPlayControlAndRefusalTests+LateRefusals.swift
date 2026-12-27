import XCTest

@testable import KotatsuCore

/// Refusals that arrive after `joinGroup` returned or while two joins overlap.
extension SyncPlayControlAndRefusalTests {
    // MARK: - Refusals after the join returned

    /// The list may omit the group, but the join is pending all the same.
    func testLateRefusalAfterAListWithoutTheGroupIsReportedOnce() async throws {
        for (type, id, reason) in Self.lateRefusals {
            for list: Response in [.json([]), Self.list("other")] {
                let f = try await makeFixture(list: list)
                try await f.service.joinGroup(id: "g1")
                await receive(f, type, id)
                await receive(f, "LibraryAccessDenied", "g1")
                await assertOutcome(
                    f, nil,
                    [
                        .groupJoining(.unnamed("g1")),
                        .joinRejected(groupId: "g1", reason: reason), .disconnected,
                    ])
            }
        }
    }

    func testLateRefusalAfterAPollWithoutTheGroupIsReportedOnce() async throws {
        let f = try await makeFixture(thenList: .json([]))
        try await f.service.joinGroup(id: "g1")
        _ = try await f.service.availableGroups()
        await receive(f, "GroupDoesNotExist", Self.zeroId)
        await receive(f, "LibraryAccessDenied", "g1")
        await assertOutcome(
            f, nil,
            .joining(Self.g1)
                + [.joinRejected(groupId: "g1", reason: .groupDoesNotExist), .disconnected])
    }

    func testLateRefusalKeepsAnEarlierConfirmedMembership() async throws {
        let f = try await makeFixture(list: .json([]))
        await receive(f, "GroupJoined", "g0", SyncPlayWireFrames.groupInfo(id: "g0", name: "N"))
        try await f.service.joinGroup(id: "g1")
        for _ in 0..<2 { await receive(f, "GroupDoesNotExist", Self.zeroId) }
        let group = SyncPlayGroup(id: "g0", name: "N")
        await assertOutcome(
            f, group,
            [
                .groupChanged(group), .groupJoining(.unnamed("g1")),
                .joinRejected(groupId: "g1", reason: .groupDoesNotExist), .groupChanged(group),
            ])
    }

    /// Confirmation, a newer change and time all settle a join for good.
    func testASettledJoinTakesNoRefusal() async throws {
        typealias Settle = (Fixture) async throws -> Void
        let cases: [(String, Duration, Settle)] = [
            (
                "GroupJoined", .seconds(60),
                {
                    await self.receive(
                        $0, "GroupJoined", "g1", SyncPlayWireFrames.groupInfo(id: "g1", name: "N"))
                }
            ),
            ("member frame", .seconds(60), { await self.receive($0, "StateUpdate", "g1") }),
            ("leave", .seconds(60), { try await $0.service.leaveGroup() }),
            ("create", .seconds(60), { _ = try? await $0.service.createGroup(name: "N") }),
            ("timeout", .zero, { await $0.service.reachConfirmationDeadline() }),
        ]
        for (name, timeout, settle) in cases {
            let f = try await makeFixture(list: .json([]), resolutionTimeout: timeout)
            try await f.service.joinGroup(id: "g1")
            try await settle(f)
            await receive(f, "GroupDoesNotExist", Self.zeroId)
            await receive(f, "LibraryAccessDenied", "g1")
            await f.service.shutdown()
            let events = try await collect(f.service.events)
            XCTAssertEqual(rejections(events), [], name)
        }
    }

    // MARK: - Confirmed membership behind a provisional one

    /// The server refuses a join before it leaves the previous group, so that
    /// membership is still ours after "g1" was published in its place.
    func testLateRefusalOfAPublishedGroupRestoresTheConfirmedMembership() async throws {
        for (type, id, reason) in Self.lateRefusals {
            let f = try await confirmedThenProvisional()
            for _ in 0..<2 { await receive(f, type, id) }
            await assertOutcome(
                f, Self.g0,
                Self.joiningOverG0
                    + [.joinRejected(groupId: "g1", reason: reason), .groupChanged(Self.g0)])
        }
    }

    /// A list says nothing about the join, so ending it silently would leave the
    /// user without a reason.
    func testAPollWithoutTheGroupKeepsTheJoinPending() async throws {
        for (type, id, reason) in Self.lateRefusals {
            let f = try await confirmedThenProvisional(thenList: .json([]))
            for _ in 0..<2 { _ = try await f.service.availableGroups() }
            let state = await f.service.membershipState
            XCTAssertEqual(state, .joining(Self.g1))
            for _ in 0..<2 { await receive(f, type, id) }
            await assertOutcome(
                f, Self.g0,
                Self.joiningOverG0
                    + [.joinRejected(groupId: "g1", reason: reason), .groupChanged(Self.g0)])
        }
    }

    /// Neither a poll that describes "g1" anew nor another provisional join
    /// says anything about "g0".
    func testTheConfirmedMembershipOutlivesFurtherProvisionalGroups() async throws {
        let renamed = SyncPlayGroup(id: "g1", name: "Renamed")
        let described = try await confirmedThenProvisional(
            thenList: .json([SyncPlayWireFrames.groupInfo(id: "g1", name: "Renamed")]))
        _ = try await described.service.availableGroups()
        await receive(described, "LibraryAccessDenied", "g1")
        await assertOutcome(
            described, Self.g0,
            Self.joiningOverG0 + [
                .groupJoining(renamed), .joinRejected(groupId: "g1", reason: .accessDenied),
                .groupChanged(Self.g0),
            ])

        // Rejoining "g0" itself does not put it in doubt either.
        let g2 = SyncPlayGroup(id: "g2", name: "N")
        for (id, joining) in [("g2", .joining(g2)), ("g0", [.groupJoining(Self.g0)])]
            as [(String, [SyncPlayEvent])]
        {
            let f = try await confirmedThenProvisional(thenList: Self.list(id))
            try await f.service.joinGroup(id: id)
            await receive(f, "LibraryAccessDenied", id)
            await assertOutcome(
                f, Self.g0,
                Self.joiningOverG0 + joining
                    + [.joinRejected(groupId: id, reason: .accessDenied), .groupChanged(Self.g0)])
        }
    }

    /// The server sends these for "g0" when it did move us, or when "g0" is gone.
    func testAConfirmedMembershipThatEndedIsNotRestored() async throws {
        for type in ["GroupLeft", "NotInGroup", "GroupDoesNotExist"] {
            let f = try await confirmedThenProvisional(thenList: .json([]))
            await receive(f, type, "g0")
            let state = await f.service.membershipState
            XCTAssertEqual(state, .joining(Self.g1), "\(type) does not concern g1")
            let current = await f.service.currentGroup
            XCTAssertNil(current, type)
            await f.service.reachConfirmationDeadline()
            await assertOutcome(
                f, nil,
                Self.joiningOverG0 + [
                    .disconnected, .groupJoining(Self.g1), .joinTimedOut(groupId: "g1"),
                    .disconnected,
                ])
        }
    }

    /// Once "g1" is confirmed or left, "g0" is history.
    func testASettledReplacementDoesNotRestoreTheConfirmedMembership() async throws {
        typealias Settle = (Fixture) async throws -> Void
        let cases: [(String, SyncPlayGroup?, [SyncPlayEvent], Settle)] = [
            (
                "GroupJoined", Self.g1, [.groupChanged(Self.g1)],
                {
                    await self.receive(
                        $0, "GroupJoined", "g1", SyncPlayWireFrames.groupInfo(id: "g1", name: "N"))
                }
            ),
            (
                "member frame", Self.g1, [.groupChanged(Self.g1)],
                { await self.receive($0, "StateUpdate", "g1") }
            ),
            ("GroupLeft", nil, [.disconnected], { await self.receive($0, "GroupLeft", "g1") }),
            ("leave", nil, [.disconnected], { try await $0.service.leaveGroup() }),
            // Answered with 204 and never identified; the server left "g0" for it.
            ("create", nil, [.disconnected], { _ = try? await $0.service.createGroup(name: "X") }),
        ]
        for (name, group, events, settle) in cases {
            let f = try await confirmedThenProvisional(thenList: .json([]))
            try await settle(f)
            _ = try await f.service.availableGroups()
            await receive(f, "LibraryAccessDenied", "g1")
            let current = await f.service.currentGroup
            XCTAssertEqual(current, group, name)
            await f.service.shutdown()
            // Whether the refusal itself is still reported is not at issue here.
            let all = try await collect(f.service.events)
            XCTAssertEqual(
                all.filter { !rejections(all).contains($0) },
                Self.joiningOverG0 + events, name)
        }
    }

    /// The server left "g0" for the new group, even while that is unidentified.
    func testARefusalDuringACreationDoesNotRestoreTheConfirmedMembership() async throws {
        let f = try await confirmedThenProvisional(thenList: .json([], delay: 0.5))
        let creating = Task { try await f.service.createGroup(name: "X") }
        // The join's list, then the creation's before and after its request.
        try await waitForRequest(f, "/SyncPlay/List", count: 3)
        await receive(f, "LibraryAccessDenied", "g1")
        _ = try? await creating.value
        await assertOutcome(
            f, nil,
            Self.joiningOverG0
                + [.joinRejected(groupId: "g1", reason: .accessDenied), .disconnected])
    }

    // MARK: - Overlapping joins

    /// One frame refuses one join, whichever of the two is answered first.
    func testOneUnscopedRefusalIsClaimedByOneOfTwoOverlappingJoins() async throws {
        for isOlderFirst in [true, false] {
            let (f, joins, gates) = try await overlappingJoins()
            await receive(f, "GroupDoesNotExist", Self.zeroId)
            var errors: [Int: SyncPlayError] = [:]
            for index in isOlderFirst ? [0, 1] : [1, 0] {
                gates[index].open()
                let error = await thrownError { try await joins[index].value }
                errors[index] = error as? SyncPlayError
            }
            XCTAssertEqual(
                errors, [1: .joinRejected(groupId: "g2", reason: .groupDoesNotExist)],
                "older first: \(isOlderFirst)")
            await f.service.shutdown()
            let events = try await collect(f.service.events)
            XCTAssertEqual(rejections(events), [])
        }
    }

    /// A join the server never processed cannot be the one it refused.
    func testAFailedNewerJoinHandsTheRefusalToTheOlderOne() async throws {
        let (f, joins, gates) = try await overlappingJoins(newer: Self.failure)
        gates[0].open()
        try await joins[0].value
        await receive(f, "GroupDoesNotExist", Self.zeroId)
        gates[1].open()
        let error = await thrownError { try await joins[1].value }
        XCTAssertTrue(error is JellyfinAPIError, "\(String(describing: error))")
        await f.service.shutdown()
        let events = try await collect(f.service.events)
        XCTAssertEqual(
            rejections(events), [.joinRejected(groupId: "g1", reason: .groupDoesNotExist)])
    }

    /// The server may have carried it out, so the refusal may well be its own.
    func testACancelledNewerJoinKeepsTheRefusalFromTheOlderOne() async throws {
        let (f, joins, gates) = try await overlappingJoins()
        gates[0].open()
        try await joins[0].value
        await receive(f, "GroupDoesNotExist", Self.zeroId)
        joins[1].cancel()
        let error = await thrownError { try await joins[1].value }
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        await f.service.shutdown()
        let events = try await collect(f.service.events)
        XCTAssertEqual(rejections(events), [])
    }

    // MARK: - Helpers

    static let g0 = SyncPlayGroup(id: "g0", name: "N")
    static let g1 = SyncPlayGroup(id: "g1", name: "N")
    /// What `confirmedThenProvisional` emits.
    static let joiningOverG0: [SyncPlayEvent] = [.groupChanged(g0)] + .joining(g1)
    private static let lateRefusals: [(String, String, SyncPlayRejectionReason)] = [
        ("GroupDoesNotExist", zeroId, .groupDoesNotExist),
        ("GroupDoesNotExist", "g1", .groupDoesNotExist),
        ("LibraryAccessDenied", "g1", .accessDenied),
    ]

    /// "g0" is confirmed and "g1", which the list names, is published over it.
    func confirmedThenProvisional(
        thenList: Response? = nil, confirmationTimeout: Duration = .seconds(60)
    ) async throws -> Fixture {
        let f = try await makeFixture(
            thenList: thenList, confirmationTimeout: confirmationTimeout)
        await receive(f, "GroupJoined", "g0", SyncPlayWireFrames.groupInfo(id: "g0", name: "N"))
        try await f.service.joinGroup(id: "g1")
        let state = await f.service.membershipState
        XCTAssertEqual(state, .joining(Self.g1))
        return f
    }

    /// Joins "g1" and then "g2", both sent and each answered once its gate opens.
    private func overlappingJoins(
        newer: Response = noContent
    ) async throws -> (Fixture, [Task<Void, any Error>], [ScriptedHTTPServer.Gate]) {
        let gates = [ScriptedHTTPServer.Gate(), ScriptedHTTPServer.Gate()]
        var responses = [Self.noContent, newer]
        for index in gates.indices { responses[index].gate = gates[index] }
        let f = try await makeFixture(
            joins: ["g1": responses[0], "g2": responses[1]], list: .json([]))
        var joins: [Task<Void, any Error>] = []
        for id in ["g1", "g2"] {
            joins.append(Task { try await f.service.joinGroup(id: id) })
            try await waitForRequest(f, "/SyncPlay/Join", count: joins.count)
        }
        return (f, joins, gates)
    }

    private func rejections(_ events: [SyncPlayEvent]) -> [SyncPlayEvent] {
        events.filter { if case .joinRejected = $0 { true } else { false } }
    }
}
