import Foundation
import XCTest

@testable import KotatsuCore

final class JellyfinPlaybackServiceTests: XCTestCase {
  private let server = Server(
    id: "server", name: "Server", url: URL(string: "https://example.com")!)

  func testChoosesCompatibleDirectPlayAcrossAllSources() throws {
    let service = makeService()
    let selection = try service.selectPlayback(
      from: try sources(
        """
        [
          {"Id":"mkv","Container":"mkv","SupportsDirectPlay":true,"TranscodingUrl":"/mkv.m3u8"},
          {"Id":"mp4","Container":"mp4","SupportsDirectPlay":true}
        ]
        """))

    XCTAssertEqual(selection.source.id, "mp4")
    XCTAssertEqual(selection.route, .directPlay)
  }

  func testChoosesTranscodeBeforeCompatibleDirectStream() throws {
    let service = makeService()
    let selection = try service.selectPlayback(
      from: try sources(
        """
        [
          {"Id":"stream","Container":"mp4","SupportsDirectStream":true},
          {"Id":"transcode","Container":"mkv","TranscodingUrl":"/videos/item/main.m3u8?x=1"}
        ]
        """))

    XCTAssertEqual(selection.source.id, "transcode")
    XCTAssertEqual(selection.route, .transcode("/videos/item/main.m3u8?x=1"))
  }

  func testRejectsStaleMatroskaDirectPlayDecisionWithoutFallback() throws {
    let service = makeService()

    XCTAssertThrowsError(
      try service.selectPlayback(
        from: try sources(
          """
          [{"Id":"mkv","Container":"mkv","SupportsDirectPlay":true}]
          """))
    ) { error in
      guard case JellyfinAPIError.server(let status, _) = error else {
        return XCTFail("Unexpected error: \(error)")
      }
      XCTAssertEqual(status, 415)
    }
  }

  func testSkipsEmptyTranscodeURLAndUsesLaterRoute() throws {
    let service = makeService()
    let selection = try service.selectPlayback(
      from: try sources(
        """
        [
          {"Id":"empty","Container":"mkv","TranscodingUrl":"  "},
          {"Id":"stream","Container":"mov","SupportsDirectStream":true}
        ]
        """))

    XCTAssertEqual(selection.source.id, "stream")
    XCTAssertEqual(selection.route, .directStream)
  }

  func testEmptySourcesReportsMissingField() {
    XCTAssertThrowsError(try makeService().selectPlayback(from: [])) { error in
      guard case JellyfinAPIError.missingField(let field) = error else {
        return XCTFail("Unexpected error: \(error)")
      }
      XCTAssertEqual(field, "MediaSources")
    }
  }

  // MARK: - Play method

  func testDirectPlayIsReportedAsDirectPlay() async throws {
    try await assertReported(
      source: #"{"Id":"src","Container":"mp4","SupportsDirectPlay":true}"#,
      as: .directPlay, wireName: "DirectPlay", isTranscoded: false)
  }

  /// Regression: a direct stream used to be reported as "DirectPlay".
  func testDirectStreamIsReportedAsDirectStream() async throws {
    try await assertReported(
      source: #"{"Id":"src","Container":"mov","SupportsDirectStream":true}"#,
      as: .directStream, wireName: "DirectStream", isTranscoded: false)
  }

  func testTranscodeIsReportedAsTranscode() async throws {
    try await assertReported(
      source: #"{"Id":"src","Container":"mkv","TranscodingUrl":"/videos/i/main.m3u8?x=1"}"#,
      as: .transcode, wireName: "Transcode", isTranscoded: true)
  }

  /// Runs the real request/report flow and checks the JSON the server received.
  private func assertReported(
    source: String, as method: PlaybackPlayMethod, wireName: String, isTranscoded: Bool,
    file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let info = Data(#"{"PlaySessionId":"play-1","MediaSources":[\#(source)]}"#.utf8)
    let scripted = try ScriptedHTTPServer { request in
      request.path.contains("/PlaybackInfo")
        ? ScriptedHTTPServer.Response(body: info)
        : ScriptedHTTPServer.Response(status: 204, body: Data())
    }
    let port = try await scripted.start()
    defer { scripted.stop() }
    let service = makeService(baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)")))

    let session = try await service.requestPlayback(
      itemId: "item", audioTrackId: nil, subtitleTrackId: nil, startPositionSeconds: 0)
    XCTAssertEqual(session.playMethod, method, file: file, line: line)
    XCTAssertEqual(session.isTranscoded, isTranscoded, file: file, line: line)

    await service.reportStarted(session: session)
    await service.reportProgress(session: session, positionSeconds: 5, isPaused: false)

    for path in ["/Sessions/Playing", "/Sessions/Playing/Progress"] {
      let request = try XCTUnwrap(
        scripted.requests.first { $0.path == path }, path, file: file, line: line)
      let json = try XCTUnwrap(
        JSONSerialization.jsonObject(with: request.body) as? [String: Any], file: file, line: line)
      XCTAssertEqual(json["PlayMethod"] as? String, wireName, path, file: file, line: line)
    }
  }

  func testSessionPlayMethodDefaultsFromIsTranscodedAndDecodesOldPayloads() throws {
    func session(_ isTranscoded: Bool, _ method: PlaybackPlayMethod? = nil) -> PlaybackSession {
      PlaybackSession(
        id: "p", itemId: "i", mediaSourceId: "m", streamURL: server.url,
        isTranscoded: isTranscoded, playSessionId: "p", playMethod: method)
    }
    XCTAssertEqual(session(false).playMethod, .directPlay)
    XCTAssertEqual(session(true).playMethod, .transcode)

    let stream = session(false, .directStream)
    let encoded = try JSONEncoder().encode(stream)
    XCTAssertEqual(try JSONDecoder().decode(PlaybackSession.self, from: encoded), stream)

    var old = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    XCTAssertNotNil(old.removeValue(forKey: "playMethod"))
    let decoded = try JSONDecoder().decode(
      PlaybackSession.self, from: JSONSerialization.data(withJSONObject: old))
    XCTAssertEqual(decoded, session(false))
  }

  // MARK: - Transcode URL

  /// `URLComponents.percentEncodedQuery` traps on illegal characters, so a raw
  /// space, bracket, `#`, stray `%` or non-ASCII scalar used to crash the app.
  func testComposeTranscodeURLEscapesIllegalQueryCharacters() throws {
    let url = try makeService(baseURL: XCTUnwrap(URL(string: "https://example.com/jf/")))
      .composeTranscodeURL("/videos/i/main.m3u8?name=a b&t=[1]&h=#x&p=50%&bad=%zz&j=\u{3042}")
    XCTAssertEqual(
      url.absoluteString,
      "https://example.com/jf/videos/i/main.m3u8"
        + "?name=a%20b&t=%5B1%5D&h=%23x&p=50%25&bad=%25zz&j=%E3%81%82")
  }

  func testComposeTranscodeURLKeepsExistingEscapes() throws {
    let raw = "/videos/i%20d/main.m3u8?c=hevc,h264&k=a%2Bb%26c+d&u=x?y/z"
    let url = try makeService(baseURL: XCTUnwrap(URL(string: "https://example.com/my%20jf")))
      .composeTranscodeURL(raw)
    XCTAssertEqual(url.absoluteString, "https://example.com/my%20jf" + raw)
  }

  func testComposeTranscodeURLHandlesNoQueryMissingSlashAndAbsoluteURL() throws {
    let service = makeService()
    XCTAssertEqual(
      try service.composeTranscodeURL("videos/i/main.m3u8").absoluteString,
      "https://example.com/videos/i/main.m3u8")
    XCTAssertEqual(
      try service.composeTranscodeURL("https://cdn.example.com/a.m3u8?b=1").absoluteString,
      "https://cdn.example.com/a.m3u8?b=1")
  }

  func testUnparsableServerURLThrowsInsteadOfCrashing() throws {
    let bad = try XCTUnwrap(
      URL(dataRepresentation: Data("http://[::1".utf8), relativeTo: nil))
    XCTAssertThrowsError(try makeService(baseURL: bad).composeTranscodeURL("/v/main.m3u8")) {
      guard case JellyfinAPIError.invalidURL = $0 else { return XCTFail("Unexpected: \($0)") }
    }
  }

  private func makeService(baseURL: URL? = nil) -> JellyfinPlaybackService {
    let server = Server(id: "server", name: "Server", url: baseURL ?? server.url)
    return JellyfinPlaybackService(
      http: JellyfinHTTPClient(server: server, accessToken: "token", userId: "user"),
      deviceProfileBuilder: DeviceProfileBuilder(generation: .iPad, hardwareHEVC: true)
    )
  }

  private func sources(_ json: String) throws -> [MediaSourceDTO] {
    try JellyfinJSON.decoder.decode([MediaSourceDTO].self, from: Data(json.utf8))
  }
}
