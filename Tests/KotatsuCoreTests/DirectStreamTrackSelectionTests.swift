import XCTest

@testable import KotatsuCore

/// Which track parameters the synthesized (non-static) stream URL carries.
final class DirectStreamTrackSelectionTests: XCTestCase {
    private static let trackNames = ["AudioStreamIndex", "SubtitleStreamIndex", "SubtitleMethod"]

    func testExplicitAudioAndSubtitleAreSentOnTheStreamURL() async throws {
        let session = try await resolve(audio: 2, subtitle: 4)
        XCTAssertEqual(session.playMethod, .directStream)
        XCTAssertEqual(
            try trackQuery(session), ["AudioStreamIndex": "2", "SubtitleStreamIndex": "4"],
            "without a method the server burns the subtitle in")
        XCTAssertTrue(session.isSubtitleBurnedIn)
    }

    func testExplicitSubtitleOffDropsSubtitles() async throws {
        let session = try await resolve(audio: nil, subtitle: -1)
        XCTAssertEqual(
            try trackQuery(session), ["SubtitleStreamIndex": "-1", "SubtitleMethod": "Drop"])
        XCTAssertEqual(session.selectedSubtitleTrackId, -1)
        XCTAssertFalse(session.isSubtitleBurnedIn)
    }

    func testDefaultsSendNoTrackParameters() async throws {
        let session = try await resolve(audio: nil, subtitle: nil)
        XCTAssertEqual(try trackQuery(session), [:])
        let items = try queryItems(session)
        XCTAssertEqual(
            items.map(\.name), ["MediaSourceId", "PlaySessionId", "DeviceId", "ApiKey"])
        XCTAssertFalse(session.isSubtitleBurnedIn)
    }

    func testAudioIndexZeroIsAnExplicitChoice() async throws {
        let session = try await resolve(audio: 0, subtitle: nil)
        XCTAssertEqual(try trackQuery(session), ["AudioStreamIndex": "0"])
    }

    /// libVLC attaches this one from its delivery URL; burning it in as well
    /// would show it twice.
    func testVLCKitDoesNotRequestASubtitleWithDeliveryURLFromTheStream() async throws {
        let session = try await resolve(audio: 2, subtitle: 5, engine: .vlcKit)
        XCTAssertEqual(session.playMethod, .directStream)
        XCTAssertEqual(try trackQuery(session), ["AudioStreamIndex": "2"])
        XCTAssertNotNil(session.subtitleTracks.first { $0.id == 5 }?.deliveryURL)
        XCTAssertFalse(session.isSubtitleBurnedIn, "the player can turn it off")
    }

    /// AVPlayer cannot load a delivery URL, so the subtitle would never appear.
    func testAVPlayerHasASubtitleWithDeliveryURLBurnedIn() async throws {
        let session = try await resolve(audio: 2, subtitle: 5, engine: .avPlayer)
        XCTAssertEqual(session.playMethod, .directStream)
        XCTAssertEqual(
            try trackQuery(session), ["AudioStreamIndex": "2", "SubtitleStreamIndex": "5"])
        XCTAssertNotNil(session.subtitleTracks.first { $0.id == 5 }?.deliveryURL)
        XCTAssertTrue(session.isSubtitleBurnedIn)
    }

    /// Without a delivery URL libVLC has nothing to attach either.
    func testVLCKitHasASubtitleWithoutDeliveryURLBurnedIn() async throws {
        let session = try await resolve(audio: nil, subtitle: 4, engine: .vlcKit)
        XCTAssertEqual(try trackQuery(session), ["SubtitleStreamIndex": "4"])
        XCTAssertTrue(session.isSubtitleBurnedIn)
    }

    /// A static stream is the original file: the player picks its tracks.
    func testDirectPlayURLIsUnaffectedByTrackChoices() async throws {
        let session = try await resolve(audio: 2, subtitle: -1, route: "SupportsDirectPlay")
        XCTAssertEqual(session.playMethod, .directPlay)
        XCTAssertEqual(try trackQuery(session), [:])
        XCTAssertTrue(try queryItems(session).contains(URLQueryItem(name: "Static", value: "true")))
    }

    func testEmbeddedSubtitleOfADirectPlayIsNotBurnedIn() async throws {
        let session = try await resolve(audio: nil, subtitle: 4, route: "SupportsDirectPlay")
        XCTAssertEqual(session.playMethod, .directPlay)
        XCTAssertFalse(session.isSubtitleBurnedIn)
    }

    // MARK: - Transcodes

    /// The server states in the URL how it delivers the subtitle.
    func testTranscodeIsBurnedInOnlyWhenTheServerEncodesTheSubtitle() async throws {
        let cases: [(query: String, subtitle: Int?, isBurnedIn: Bool)] = [
            ("&SubtitleStreamIndex=4&SubtitleMethod=Encode", 4, true),
            ("&subtitleStreamIndex=4&subtitleMethod=encode", 4, true),
            // Chosen by the server: burned in all the same.
            ("&SubtitleStreamIndex=4&SubtitleMethod=Encode", nil, true),
            ("&SubtitleStreamIndex=4&SubtitleMethod=Hls", 4, false),
            ("&SubtitleStreamIndex=4&SubtitleMethod=Embed", 4, false),
            ("&SubtitleStreamIndex=4", 4, false),
            ("", 5, false),  // external: the server leaves it out of the URL
            ("&SubtitleMethod=Encode", -1, false),
            ("&SubtitleStreamIndex=-1&SubtitleMethod=Encode", -1, false),
        ]
        for (query, subtitle, isBurnedIn) in cases {
            let session = try await resolve(
                audio: nil, subtitle: subtitle, transcodingURL: "/videos/i/master.m3u8?a=1\(query)")
            XCTAssertEqual(session.playMethod, .transcode)
            XCTAssertEqual(session.isSubtitleBurnedIn, isBurnedIn, query)
        }
    }

    // MARK: - Coding

    func testBurnInSurvivesCodingAndDefaultsToFalse() async throws {
        let session = try await resolve(audio: nil, subtitle: 4)
        let data = try JSONEncoder().encode(session)
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSession.self, from: data), session)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(object.removeValue(forKey: "isSubtitleBurnedIn"))
        let old = try JSONSerialization.data(withJSONObject: object)
        XCTAssertFalse(
            try JSONDecoder().decode(PlaybackSession.self, from: old).isSubtitleBurnedIn)
    }

    // MARK: - Helpers

    private func resolve(
        audio: Int?, subtitle: Int?, route: String = "SupportsDirectStream",
        transcodingURL: String = "", engine: DeviceProfileEngine = .avPlayer
    ) async throws -> PlaybackSession {
        let info = Data(
            """
            {"PlaySessionId":"play","MediaSources":[{"Id":"src","Container":"mov","\(route)":true,
            "TranscodingUrl":"\(transcodingURL)",
            "MediaStreams":[{"Index":0,"Type":"Audio"},{"Index":2,"Type":"Audio"},
            {"Index":4,"Type":"Subtitle"},
            {"Index":5,"Type":"Subtitle","DeliveryUrl":"/Videos/i/src/Subtitles/5/0/Stream.srt"}]}]}
            """.utf8)
        let server = try ScriptedHTTPServer { _ in ScriptedHTTPServer.Response(body: info) }
        defer { server.stop() }
        let port = try await server.start()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let service = JellyfinPlaybackService(
            http: JellyfinHTTPClient(
                server: Server(id: "s", name: "s", url: url), accessToken: "token", userId: "user",
                deviceId: "device"),
            deviceProfileBuilder: DeviceProfileBuilder(generation: .iPad, hardwareHEVC: true))
        return try await service.resolvePlayback(
            PlaybackRequest(
                itemId: "item", audioTrackId: audio, subtitleTrackId: subtitle,
                startPositionSeconds: 0, engine: engine))
    }

    private func queryItems(_ session: PlaybackSession) throws -> [URLQueryItem] {
        try XCTUnwrap(
            URLComponents(url: session.streamURL, resolvingAgainstBaseURL: false)?.queryItems)
    }

    private func trackQuery(_ session: PlaybackSession) throws -> [String: String] {
        let items = try queryItems(session).filter { Self.trackNames.contains($0.name) }
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }
}
