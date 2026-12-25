import XCTest

@testable import KotatsuCore

/// Whether a buffering report or a group stop was delivered is visible to its caller.
final class SyncPlayBufferingAndStopTests: XCTestCase {
    private typealias Response = ScriptedHTTPServer.Response
    private typealias Send = @Sendable (any SyncPlayService) async throws -> Void
    private static let requests: [(path: String, send: Send)] = [
        (
            "/SyncPlay/Buffering",
            {
                try await $0.notifyBuffering(
                    positionSeconds: 1.5, isPlaying: true, playlistItemId: "p")
            }
        ),
        ("/SyncPlay/Stop", { try await $0.stopGroup() }),
    ]

    func testTheyReturnOnceTheServerAccepted() async throws {
        let (server, service) = try await makeService(Response(status: 204, body: Data()))
        for request in Self.requests { try await request.send(service) }
        XCTAssertEqual(server.requests.map(\.path), Self.requests.map(\.path))
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: server.requests[0].body) as? [String: Any])
        XCTAssertEqual(body["PositionTicks"] as? Int, 15_000_000)
        XCTAssertEqual(body["IsPlaying"] as? Bool, true)
        XCTAssertEqual(body["PlaylistItemId"] as? String, "p")
    }

    func testTheyThrowTheHTTPError() async throws {
        let (_, service) = try await makeService(Response(status: 503, body: Data()))
        for request in Self.requests {
            let error = await thrownError { try await request.send(service) }
            guard case .server(503, _) = error as? JellyfinAPIError else {
                return XCTFail("\(request.path): got \(String(describing: error))")
            }
        }
    }

    func testTheyThrowWhenTheServerIsUnreachable() async throws {
        let (server, service) = try await makeService(Response(status: 204, body: Data()))
        server.stop()
        for request in Self.requests {
            let error = await thrownError { try await request.send(service) }
            guard case .transport = error as? JellyfinAPIError else {
                return XCTFail("\(request.path): got \(String(describing: error))")
            }
        }
    }

    func testCancellationIsPreserved() async throws {
        for request in Self.requests {
            let (server, service) = try await makeService(
                Response(status: 204, body: Data(), delay: 60))
            let sending = Task { try await request.send(service) }
            for _ in 0..<1000 where server.requests.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(server.requests.isEmpty)
            sending.cancel()
            let error = await thrownError { try await sending.value }
            XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        }
    }

    func testTheMockFailsExactlyTheNextOfEach() async throws {
        let mock = MockSyncPlayService()
        await mock.setNextBufferingError(JellyfinAPIError.rateLimited)
        await mock.setNextStopError(JellyfinAPIError.rateLimited)
        for request in Self.requests {
            let error = await thrownError { try await request.send(mock) }
            guard case .rateLimited = error as? JellyfinAPIError else {
                return XCTFail("\(request.path): got \(String(describing: error))")
            }
        }
        // Only a stop that succeeded reaches the group, so the pause comes first.
        try await mock.sendPause()
        for request in Self.requests { try await request.send(mock) }
        var events = mock.events.makeAsyncIterator()
        let first = await events.next()
        let second = await events.next()
        XCTAssertEqual([first, second], [.pause(positionSeconds: 0), .stop])
    }

    // MARK: - Helpers

    private func makeService(
        _ response: Response
    ) async throws -> (ScriptedHTTPServer, JellyfinSyncPlayService) {
        let server = try ScriptedHTTPServer { _ in response }
        let port = try await server.start()
        addTeardownBlock { server.stop() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let http = JellyfinHTTPClient(
            server: Server(id: "s", name: "s", url: url), accessToken: "token", userId: "user",
            deviceId: "device")
        return (server, JellyfinSyncPlayService(http: http))
    }

    private func thrownError(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }
}
