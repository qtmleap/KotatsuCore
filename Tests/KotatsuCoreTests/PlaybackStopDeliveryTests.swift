import XCTest

@testable import KotatsuCore

/// Whether the terminal stop report reached the server is visible to its caller.
final class PlaybackStopDeliveryTests: XCTestCase {
    private typealias Response = ScriptedHTTPServer.Response
    private static let noContent = Response(status: 204, body: Data())
    private static let session = PlaybackSession(
        id: "play", itemId: "item", mediaSourceId: "source",
        streamURL: URL(fileURLWithPath: "/dev/null"), isTranscoded: false, audioTracks: [],
        subtitleTracks: [], playSessionId: "play")

    // MARK: - Jellyfin

    func testReturnsOnceTheServerAcceptedTheReport() async throws {
        let (server, service) = try await makeService()
        try await service.reportStoppedThrowing(
            session: Self.session, positionSeconds: 1.5, failed: true)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(request.path, "/Sessions/Playing/Stopped")
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(body["ItemId"] as? String, "item")
        XCTAssertEqual(body["PlaySessionId"] as? String, "play")
        XCTAssertEqual(body["PositionTicks"] as? Int, 15_000_000)
        XCTAssertEqual(body["Failed"] as? Bool, true)
    }

    func testThrowsTheHTTPErrorThatReportStoppedSwallows() async throws {
        let (server, service) = try await makeService(Response(status: 503, body: Data()))
        let error = await stopError(service)
        guard case .server(503, _) = error as? JellyfinAPIError else {
            return XCTFail("expected HTTP 503, got \(String(describing: error))")
        }
        await service.reportStopped(session: Self.session, positionSeconds: 0, failed: false)
        XCTAssertEqual(server.requests.count, 2)
    }

    /// The caller decides about a retry from this.
    func testFailuresTellWhetherARetryCanHelp() async throws {
        for (status, isTransient) in [(500, true), (429, true), (401, false), (404, false)] {
            let (_, service) = try await makeService(Response(status: status, body: Data()))
            let error = await stopError(service) as? JellyfinAPIError
            XCTAssertEqual(error?.isTransient, isTransient, "\(status)")
        }
    }

    func testThrowsWhenTheServerIsUnreachable() async throws {
        let (server, service) = try await makeService()
        server.stop()
        let error = await stopError(service)
        guard case .transport = error as? JellyfinAPIError else {
            return XCTFail("expected a transport error, got \(String(describing: error))")
        }
    }

    func testCancellationIsPreserved() async throws {
        let (server, service) = try await makeService(
            Response(status: 204, body: Data(), delay: 60))
        let stopping = Task {
            try await service.reportStoppedThrowing(
                session: Self.session, positionSeconds: 0, failed: false)
        }
        for _ in 0..<1000 where server.requests.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(server.requests.isEmpty)
        stopping.cancel()
        do {
            try await stopping.value
            XCTFail("a cancelled report was not delivered")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    // MARK: - Mock and default

    func testMockFailsWithTheInjectedError() async throws {
        let service: any PlaybackService = MockPlaybackService(
            stopError: JellyfinAPIError.unauthorized)
        guard case .unauthorized = await stopError(service) as? JellyfinAPIError else {
            return XCTFail("expected the injected error")
        }
        await service.reportStopped(session: Self.session, positionSeconds: 0, failed: false)
        let succeeding = await stopError(MockPlaybackService())
        XCTAssertNil(succeeding)
    }

    func testMockHandlerCanFailOnceAndThenSucceed() async throws {
        let calls = Calls()
        let service = MockPlaybackService { session, position, failed in
            if await calls.record("\(session.id) \(position) \(failed)") == 1 {
                throw JellyfinAPIError.rateLimited
            }
        }
        let first = await stopError(service)
        XCTAssertNotNil(first)
        let second = await stopError(service)
        XCTAssertNil(second)
        let log = await calls.log
        XCTAssertEqual(log, ["play 7.0 false", "play 7.0 false"])
    }

    func testAConformerWithoutTheThrowingVariantStillGetsTheReport() async throws {
        let legacy = LegacyPlaybackService()
        let error = await stopError(legacy)
        XCTAssertNil(error)
        let log = await legacy.calls.log
        XCTAssertEqual(log, ["play 7.0 false"])
    }

    // MARK: - Helpers

    private actor Calls {
        private(set) var log: [String] = []
        @discardableResult
        func record(_ call: String) -> Int {
            log.append(call)
            return log.count
        }
    }

    private struct LegacyPlaybackService: PlaybackService {
        let calls = Calls()
        func requestPlayback(
            itemId: String, audioTrackId: Int?, subtitleTrackId: Int?,
            startPositionSeconds: TimeInterval
        ) async throws -> PlaybackSession { throw JellyfinAPIError.notFound }
        func reportStarted(session: PlaybackSession) async {}
        func reportProgress(
            session: PlaybackSession, positionSeconds: TimeInterval, isPaused: Bool
        ) async {}
        func reportStopped(
            session: PlaybackSession, positionSeconds: TimeInterval, failed: Bool
        ) async {
            await calls.record("\(session.id) \(positionSeconds) \(failed)")
        }
    }

    private func stopError(_ service: any PlaybackService) async -> (any Error)? {
        do {
            try await service.reportStoppedThrowing(
                session: Self.session, positionSeconds: 7, failed: false)
            return nil
        } catch {
            return error
        }
    }

    private func makeService(
        _ response: Response = noContent
    ) async throws -> (ScriptedHTTPServer, any PlaybackService) {
        let server = try ScriptedHTTPServer { _ in response }
        let port = try await server.start()
        addTeardownBlock { server.stop() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let http = JellyfinHTTPClient(
            server: Server(id: "s", name: "s", url: url), accessToken: "token", userId: "user",
            deviceId: "device")
        return (server, JellyfinPlaybackService(http: http))
    }
}
