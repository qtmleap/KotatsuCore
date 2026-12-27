import XCTest

@testable import KotatsuCore

final class SyncPlayClockSyncTests: XCTestCase {
    // MARK: - Estimator

    /// One exchange `at` seconds in, against a server `skew` seconds ahead.
    private func record(
        _ estimator: inout SyncPlayClockEstimator, at: TimeInterval, skew: TimeInterval,
        uplink: TimeInterval, downlink: TimeInterval, processing: TimeInterval = 0.02
    ) -> SyncPlayTimeSync {
        let t0 = Date(timeIntervalSince1970: 1_000_000 + at)
        let received = t0.addingTimeInterval(uplink)
        let sent = received.addingTimeInterval(processing)
        return estimator.recordSample(
            clientSend: t0, serverReceive: received.addingTimeInterval(skew),
            serverTransmit: sent.addingTimeInterval(skew),
            clientReceive: sent.addingTimeInterval(downlink))
    }

    func testRecoversSkewAndRoundTripWithoutProcessingTime() {
        var estimator = SyncPlayClockEstimator()
        XCTAssertNil(estimator.current)
        XCTAssertEqual(estimator.clockOffsetSeconds, 0)

        let sync = record(
            &estimator, at: 0, skew: 2.5, uplink: 0.05, downlink: 0.05, processing: 0.3)
        XCTAssertEqual(sync.clockOffsetSeconds, 2.5, accuracy: 1e-5)
        XCTAssertEqual(sync.roundTripSeconds, 0.1, accuracy: 1e-5)

        let local = Date(timeIntervalSince1970: 5000)
        let server = Date(timeIntervalSince1970: 5002.5)
        XCTAssertEqual(
            sync.serverDate(forLocalDate: local).timeIntervalSince(server), 0, accuracy: 1e-5)
        XCTAssertEqual(
            sync.localDate(forServerDate: server).timeIntervalSince(local), 0, accuracy: 1e-5)
    }

    func testNegativeSkew() {
        var estimator = SyncPlayClockEstimator()
        let sync = record(&estimator, at: 0, skew: -4, uplink: 0.05, downlink: 0.05)
        XCTAssertEqual(sync.clockOffsetSeconds, -4, accuracy: 1e-5)
    }

    /// 900 ms of one-way jitter would shift the offset by 450 ms.
    func testJitterSpikeDoesNotReplaceTheBestSample() {
        var estimator = SyncPlayClockEstimator()
        _ = record(&estimator, at: 0, skew: 2.5, uplink: 0.05, downlink: 0.05)
        let after = record(&estimator, at: 1, skew: 2.5, uplink: 0.95, downlink: 0.05)
        XCTAssertEqual(after.clockOffsetSeconds, 2.5, accuracy: 1e-5)
        XCTAssertEqual(after.roundTripSeconds, 0.1, accuracy: 1e-5)
        XCTAssertEqual(estimator.current, after)
    }

    func testBestSampleExpiresWithTheWindow() {
        var estimator = SyncPlayClockEstimator(windowSize: 5)
        _ = record(&estimator, at: 0, skew: 2.5, uplink: 0.01, downlink: 0.01)
        for i in 1...4 {
            _ = record(&estimator, at: Double(i), skew: 3, uplink: 0.05, downlink: 0.05)
        }
        XCTAssertEqual(estimator.clockOffsetSeconds, 2.5, accuracy: 1e-5)
        _ = record(&estimator, at: 5, skew: 3, uplink: 0.05, downlink: 0.05)
        XCTAssertEqual(estimator.clockOffsetSeconds, 3, accuracy: 1e-5)
    }

    // MARK: - Service

    /// Far larger than any scheduling delay, so a missing adjustment cannot
    /// pass by accident.
    private static let skew: TimeInterval = 3600.25

    func testRefreshMeasuresThenPingsAndIsNeverServedFromCache() async throws {
        let f = try await makeFixture()
        let measured = await f.service.refreshClockSync()
        let sync = try XCTUnwrap(measured)
        // The error of the estimate is bounded by half the round trip.
        XCTAssertEqual(
            sync.clockOffsetSeconds, Self.skew, accuracy: sync.roundTripSeconds / 2 + 0.002)
        let offset = await f.service.clockOffsetSeconds
        XCTAssertEqual(offset, sync.clockOffsetSeconds)

        XCTAssertEqual(f.calls, ["GET /GetUtcTime", "POST /SyncPlay/Ping"])
        let ping = try body(f, "/SyncPlay/Ping")
        XCTAssertEqual(ping["Ping"] as? Int, Int((sync.roundTripSeconds * 1000).rounded()))

        await f.service.refreshClockSync()
        XCTAssertEqual(f.calls.filter { $0 == "GET /GetUtcTime" }.count, 2)
    }

    func testReadyAndBufferingCarryServerTime() async throws {
        let f = try await makeFixture()
        await f.service.refreshClockSync()
        let offset = await f.service.clockOffsetSeconds

        let before = Date().addingTimeInterval(offset)
        await f.service.notifyReady(positionSeconds: 1, isPlaying: true, playlistItemId: "p")
        try await f.service.notifyBuffering(positionSeconds: 1, isPlaying: true, playlistItemId: "p")
        let after = Date().addingTimeInterval(offset)

        // Millisecond bounds also prove that `When` keeps its fraction.
        for path in ["/SyncPlay/Ready", "/SyncPlay/Buffering"] {
            let when = try sentDate(try body(f, path))
            XCTAssertGreaterThanOrEqual(when, before.addingTimeInterval(-0.002), path)
            XCTAssertLessThanOrEqual(when, after.addingTimeInterval(0.002), path)
        }
    }

    func testReadyFallsBackToLocalTimeWhenTheServerHasNoClock() async throws {
        let f = try await makeFixture(utcTime: .missing)
        let measured = await f.service.refreshClockSync()
        XCTAssertNil(measured)
        XCTAssertEqual(f.calls, ["GET /GetUtcTime"], "nothing was measured, nothing to report")

        let before = Date()
        await f.service.notifyReady(positionSeconds: 0, isPlaying: false, playlistItemId: nil)
        let when = try sentDate(body(f, "/SyncPlay/Ready"))
        XCTAssertGreaterThanOrEqual(when, before.addingTimeInterval(-0.002))
        XCTAssertLessThanOrEqual(when, Date().addingTimeInterval(0.002))
    }

    func testCreateAndJoinMeasureWithoutCountingAsGroupAction() async throws {
        let f = try await makeFixture()
        _ = try await f.service.createGroup(name: "g")
        try await waitUntil("sync after create") { f.pings == 1 }
        // Otherwise a stale unscoped NotInGroup would end the new membership.
        let recorded = await f.service.hasGroupActionOnCurrentSocket
        XCTAssertFalse(recorded)

        try await waitUntil("idle") { await f.service.clockSyncTask == nil }
        try await f.service.joinGroup(id: "group-1")
        try await waitUntil("sync after join") { f.pings == 2 }
    }

    func testUnansweredClockRequestDoesNotBlockCreatingAGroup() async throws {
        let f = try await makeFixture(utcTime: .hanging)
        let group = try await f.service.createGroup(name: "g")
        XCTAssertEqual(group.id, "group-1")
        let pending = await f.service.clockSyncTask
        XCTAssertNotNil(pending)
        await f.service.shutdown()
        await pending?.value
        XCTAssertEqual(f.pings, 0)
    }

    func testKeepAliveMeasuresPeriodicallyOnlyInsideAGroup() async throws {
        let keepAlives = Counter()
        let f = try await makeFixture(keepAliveInterval: .milliseconds(20), keepAlives: keepAlives)
        _ = try await f.service.availableGroups()
        try await waitUntil("keepalives outside a group") { keepAlives.value >= 3 }
        XCTAssertFalse(f.calls.contains("GET /GetUtcTime"))

        _ = try await f.service.createGroup(name: "g")
        try await waitUntil("periodic syncs") { f.pings >= 3 }
    }

    // MARK: - Helpers

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    private enum UtcTime {
        case answered
        case missing
        case hanging
    }

    private struct Fixture {
        let server: ScriptedHTTPServer
        let service: JellyfinSyncPlayService
        var calls: [String] {
            server.requests.map { "\($0.method) \($0.path.prefix { $0 != "?" })" }
        }
        var pings: Int { calls.filter { $0 == "POST /SyncPlay/Ping" }.count }
    }

    /// The `/socket` handshake is never answered, so the socket stays allocated
    /// and its keepalive loop runs with the injected sender.
    private func makeFixture(
        utcTime: UtcTime = .answered, keepAliveInterval: Duration = .seconds(60),
        keepAlives: Counter = Counter()
    ) async throws -> Fixture {
        let group = ["GroupId": "group-1", "GroupName": "g"]
        let server = try ScriptedHTTPServer { request in
            switch request.path.prefix(while: { $0 != "?" }) {
            case "/GetUtcTime":
                if utcTime == .missing { return .init(status: 404) }
                let now = Self.dotNetTimestamp(Date().addingTimeInterval(Self.skew))
                var response = ScriptedHTTPServer.Response.json(
                    ["RequestReceptionTime": now, "ResponseTransmissionTime": now])
                // A proxy may mark it cacheable; the client must ask again anyway.
                response.headers["Cache-Control"] = "max-age=600"
                if utcTime == .hanging { response.delay = 60 }
                return response
            case "/socket": return .init(status: 400, delay: 60)
            case "/SyncPlay/List": return .json([group])
            case "/SyncPlay/New": return .json(group)
            default: return .init(status: 204, body: Data())
            }
        }
        let port = try await server.start()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let session = URLSession(configuration: .ephemeral)
        let service = JellyfinSyncPlayService(
            http: JellyfinHTTPClient(
                server: Server(id: "s", name: "s", url: url), accessToken: "token",
                userId: "user", deviceId: "device"),
            urlSession: session, reconnectDelays: [], keepAliveInterval: keepAliveInterval,
            sendKeepAlive: { _ in keepAlives.increment() }, socketReadyTimeout: .zero)
        addTeardownBlock {
            await service.shutdown()
            session.invalidateAndCancel()
            server.stop()
        }
        return Fixture(server: server, service: service)
    }

    /// .NET writes seven fractional digits.
    private static func dotNetTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date).replacingOccurrences(of: "Z", with: "0000Z")
    }

    private func body(_ f: Fixture, _ path: String) throws -> [String: Any] {
        let request = try XCTUnwrap(f.server.requests.first { $0.path == path }, path)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    }

    private func sentDate(_ body: [String: Any]) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try XCTUnwrap(formatter.date(from: XCTUnwrap(body["When"] as? String)))
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<2000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SyncPlayWireServer.WireError.timeout(what)
    }
}
