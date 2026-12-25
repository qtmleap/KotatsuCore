import XCTest

@testable import KotatsuCore

/// More on which membership change wins while a creation is in flight.
extension SyncPlayReadyAndCreateGroupTests {
    /// The creation never learns its group; giving up must not end the join.
    func testJoinWhileCreationWaitsForGroupJoinedWins() async throws {
        let f = try await makeFixture(
            lists: Self.ambiguousLists + [.json([Self.info("target", "Target")])],
            grace: .seconds(600))
        await f.service.ensureSocketConnected()
        let creating = Task { try await f.service.createGroup(name: "Movie Night") }
        try await waitUntilWaitingForGroupJoined(f)
        try await f.service.joinGroup(id: "target")
        let error = await thrownError { _ = try await creating.value }
        XCTAssertTrue(error is JellyfinAPIError, "\(String(describing: error))")
        let (current, events) = await outcome(f)
        XCTAssertNil(current, "joining, not confirmed")
        XCTAssertEqual(events, .joining(SyncPlayGroup(id: "target", name: "Target")))
    }

    func testLeaveWhileCreationWaitsForGroupJoinedDisconnectsOnce() async throws {
        let f = try await makeFixture(lists: Self.ambiguousLists, grace: .seconds(600))
        await join(f, "old", "Previous")
        await f.service.ensureSocketConnected()
        let creating = Task { try await f.service.createGroup(name: "Movie Night") }
        try await waitUntilWaitingForGroupJoined(f)
        try await f.service.leaveGroup()
        let error = await thrownError { _ = try await creating.value }
        XCTAssertNotNil(error)
        let (current, events) = await outcome(f)
        XCTAssertNil(current)
        XCTAssertEqual(
            events, [.groupChanged(SyncPlayGroup(id: "old", name: "Previous")), .disconnected])
    }

    /// The server refused the join, so the created group is still the real one.
    func testAFailedJoinDoesNotSupersedeTheCreation() async throws {
        let f = try await makeFixture(lists: Self.slowlyIdentifiedLists, join: Self.failure)
        let creating = try await createUntilIdentifying(f)
        let error = await thrownError { try await f.service.joinGroup(id: "target") }
        XCTAssertNotNil(error)
        let group = try await creating.value
        let (current, events) = await outcome(f)
        XCTAssertEqual(current, group)
        XCTAssertEqual(events, [.groupChanged(group)])
    }

    /// Asking for the group now would undo the leave on the server.
    func testLeaveBeforeTheCreationRequestAbandonsIt() async throws {
        let f = try await makeFixture(lists: [.json([], delay: 0.5)])
        let creating = Task { try await f.service.createGroup(name: "Movie Night") }
        try await waitUntil("prior list") { !f.server.requests.isEmpty }
        try await f.service.leaveGroup()
        let error = await thrownError { _ = try await creating.value }
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        XCTAssertFalse(f.server.requests.contains { $0.path == "/SyncPlay/New" })
    }

    // MARK: - An older join still reading the list

    /// The creation's `GroupJoined` overtakes its response, and the older join's
    /// list completes in between. The created group must survive both.
    func testOlderJoinCannotRestoreItsGroupAfterTheCreationsGroupJoined() async throws {
        let f = try await makeFixture(
            lists: Self.listsAnsweringTheJoinLate, new: Self.lateNoContent)
        await f.service.ensureSocketConnected()
        let joining = try await joinUntilListing(f)
        let creating = Task { try await f.service.createGroup(name: "Movie Night") }
        try await waitUntil("creation request") {
            f.server.requests.contains { $0.path == "/SyncPlay/New" }
        }
        await join(f, "b", "Movie Night")

        try await joining.value
        let whileCreating = await f.service.currentGroup
        XCTAssertEqual(whileCreating?.id, "b", "the join's list must not restore its group")
        let isStillCreating = await f.service.pendingCreation != nil
        XCTAssertTrue(isStillCreating, "the join has to finish before the creation")

        let created = try await creating.value
        XCTAssertEqual(created.id, "b")
        let (current, events) = await outcome(f)
        XCTAssertEqual(current, created)
        XCTAssertEqual(events, [.groupJoining(.unnamed("a")), .groupChanged(created)])
    }

    /// Nobody waits for the creation any more, but the server did carry it out.
    func testOlderJoinCannotOverwriteTheGroupOfACancelledCreation() async throws {
        let f = try await makeFixture(
            lists: Self.listsAnsweringTheJoinLate, new: Self.lateNoContent)
        await f.service.ensureSocketConnected()
        let joining = try await joinUntilListing(f)
        let creating = Task { try await f.service.createGroup(name: "Movie Night") }
        try await waitUntil("creation request") {
            f.server.requests.contains { $0.path == "/SyncPlay/New" }
        }
        creating.cancel()
        let error = await thrownError { _ = try await creating.value }
        XCTAssertNotNil(error)
        await join(f, "b", "Movie Night")

        try await joining.value
        let (current, events) = await outcome(f)
        XCTAssertEqual(current?.id, "b")
        XCTAssertEqual(
            events,
            [
                .groupJoining(.unnamed("a")),
                .groupChanged(SyncPlayGroup(id: "b", name: "Movie Night")),
            ])
    }

    /// A late confirmation of the group being left supersedes no leave.
    func testGroupJoinedDuringALeaveDoesNotCancelTheLeave() async throws {
        let f = try await makeFixture(leave: Self.lateNoContent)
        await f.service.ensureSocketConnected()
        let leaving = Task { try await f.service.leaveGroup() }
        try await waitUntil("leave request") {
            f.server.requests.contains { $0.path == "/SyncPlay/Leave" }
        }
        await join(f, "a", "Earlier")
        try await leaving.value
        let (current, events) = await outcome(f)
        XCTAssertNil(current)
        XCTAssertEqual(
            events, [.groupChanged(SyncPlayGroup(id: "a", name: "Earlier")), .disconnected])
    }

    /// The join reads the first list, which arrives after the creation has read
    /// the second one but before `lateNoContent`.
    private static var listsAnsweringTheJoinLate: [Response] {
        [.json([info("a", "Earlier")], delay: 1), .json([info("a", "Earlier")])]
    }

    private static var lateNoContent: Response { Response(status: 204, body: Data(), delay: 2.5) }

    /// Returns once the join took effect and awaits the list.
    private func joinUntilListing(_ f: Fixture) async throws -> Task<Void, any Error> {
        let joining = Task { try await f.service.joinGroup(id: "a") }
        try await waitUntil("the join's list") {
            f.server.requests.contains { $0.path.hasPrefix("/SyncPlay/List") }
        }
        return joining
    }
}
