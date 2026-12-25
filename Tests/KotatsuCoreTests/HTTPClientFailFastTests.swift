import XCTest

@testable import KotatsuCore

final class HTTPClientFailFastTests: XCTestCase {
    /// Reads the live session, not the object it was configured from.
    func testSessionDoesNotWaitForConnectivity() throws {
        let configuration = try makeClient(port: 1).sessionConfiguration
        XCTAssertFalse(configuration.waitsForConnectivity)
        XCTAssertLessThanOrEqual(configuration.timeoutIntervalForResource, 60)
        XCTAssertLessThanOrEqual(configuration.timeoutIntervalForRequest, 30)
    }

    func testUnreachableServerSurfacesATransientTransportError() async throws {
        let server = try ScriptedHTTPServer { _ in .init() }
        let port = try await server.start()
        server.stop()

        do {
            _ = try await makeClient(port: port).send(GetUtcTimeRequest())
            XCTFail("Nothing listens on the port any more")
        } catch let error as JellyfinAPIError {
            guard case .transport = error else { return XCTFail("Unexpected \(error)") }
            XCTAssertTrue(error.isTransient)
        }
    }

    private func makeClient(port: UInt16) throws -> JellyfinHTTPClient {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        return JellyfinHTTPClient(server: Server(id: "s", name: "s", url: url))
    }
}
