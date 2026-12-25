import XCTest

@testable import KotatsuCore

/// A position that `Int64` cannot hold must not crash the app.
final class PlaybackTicksTests: XCTestCase {
    private func ticks(_ seconds: TimeInterval) -> Int64 {
        PlaybackTicks.ticks(fromSeconds: seconds)
    }

    func testOrdinaryPositionsAreRoundedToTheNearestTick() {
        XCTAssertEqual(ticks(1), 10_000_000)
        XCTAssertEqual(ticks(12.345), 123_450_000)
        XCTAssertEqual(ticks(3600.5), 36_005_000_000)
        XCTAssertEqual(ticks(0.000_000_1), 1)
        XCTAssertEqual(ticks(0.000_000_04), 0)
        XCTAssertEqual(ticks(.leastNonzeroMagnitude), 0)
        // Dividing and multiplying is inexact; truncating could lose a tick.
        for ticks in stride(from: Int64(1), to: 1_000_000_000, by: 7_654_321) {
            XCTAssertEqual(self.ticks(Double(ticks) / 10_000_000), ticks)
        }
    }

    func testNothingBeforeTheStart() {
        for seconds in [0, -0.0, -1, -12.345, -Double.greatestFiniteMagnitude] {
            XCTAssertEqual(ticks(seconds), 0, "\(seconds)")
        }
    }

    func testNonFinitePositionsAreZero() {
        for seconds in [Double.nan, .signalingNaN, .infinity, -.infinity] {
            XCTAssertEqual(ticks(seconds), 0, "\(seconds)")
        }
    }

    func testTooLargePositionsAreClamped() {
        XCTAssertEqual(ticks(.greatestFiniteMagnitude), .max, "the product is infinite")
        XCTAssertEqual(ticks(1e300), .max)
        XCTAssertEqual(ticks(Double(Int64.max)), .max)
    }

    /// 2^63 is the smallest `Double` that does not fit; the one below it does.
    func testTheBoundary() {
        let limit = Double(Int64.max)
        XCTAssertEqual(limit, 0x1p63)
        XCTAssertEqual(ticks(limit / 10_000_000), .max)

        // The largest position whose product stays below the limit.
        var seconds = limit / 10_000_000
        while seconds * 10_000_000 >= limit { seconds = seconds.nextDown }
        let below = ticks(seconds)
        XCTAssertEqual(below, Int64(seconds * 10_000_000))
        XCTAssertLessThan(below, .max)
        XCTAssertGreaterThan(below, .max - 10_000)
        XCTAssertEqual(ticks(seconds.nextUp), .max)
    }

    // MARK: - Through the services

    /// The server's own largest position, sent back to it.
    func testTheLargestServerPositionSurvivesTheRoundTrip() async throws {
        let json = #"{"Id":"m","UserData":{"PlaybackPositionTicks":\#(Int64.max)}}"#
        let item = try JellyfinJSON.decoder.decode(BaseItemDTO.self, from: Data(json.utf8))
        let seconds = try XCTUnwrap(item.userData?.playbackPositionSeconds)
        XCTAssertEqual(ticks(seconds), .max)
        try await assertSent(seconds, as: .max)
    }

    func testNonFinitePositionsAreSentAsZero() async throws {
        for seconds in [Double.nan, .infinity, -5] { try await assertSent(seconds, as: 0) }
    }

    /// Every request that carries a position.
    private func assertSent(_ seconds: TimeInterval, as expected: Int64) async throws {
        let info = Data(
            #"{"MediaSources":[{"Id":"src","Container":"mp4","SupportsDirectPlay":true}]}"#.utf8)
        let server = try ScriptedHTTPServer { request in
            request.path.contains("/PlaybackInfo")
                ? ScriptedHTTPServer.Response(body: info)
                : ScriptedHTTPServer.Response(status: 204, body: Data())
        }
        let port = try await server.start()
        defer { server.stop() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let http = JellyfinHTTPClient(
            server: Server(id: "s", name: "s", url: url), accessToken: "token", userId: "user",
            deviceId: "device")

        let playback = JellyfinPlaybackService(
            http: http, deviceProfileBuilder: DeviceProfileBuilder(generation: .iPad))
        let session = try await playback.requestPlayback(
            itemId: "i", audioTrackId: nil, subtitleTrackId: nil, startPositionSeconds: seconds)
        await playback.reportStarted(session: session)
        await playback.reportProgress(session: session, positionSeconds: seconds, isPaused: false)
        await playback.reportStopped(session: session, positionSeconds: seconds, failed: false)

        let syncPlay = JellyfinSyncPlayService(http: http)
        try await syncPlay.sendSeek(toSeconds: seconds)
        try await syncPlay.setNewQueue(itemIds: ["i"], startPositionSeconds: seconds)
        try await syncPlay.sendReady(
            positionSeconds: seconds, isPlaying: false, playlistItemId: nil)
        try await syncPlay.notifyBuffering(
            positionSeconds: seconds, isPlaying: false, playlistItemId: nil)

        XCTAssertEqual(server.requests.count, 8)
        for request in server.requests {
            let body = try XCTUnwrap(
                JSONSerialization.jsonObject(with: request.body) as? [String: Any], request.path)
            let sent = ["PositionTicks", "StartPositionTicks", "StartTimeTicks"].compactMap {
                body[$0] as? NSNumber
            }
            XCTAssertEqual(sent.map(\.int64Value), [expected], request.path)
        }
    }
}
