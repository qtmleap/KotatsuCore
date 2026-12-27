import XCTest

@testable import KotatsuCore

final class VLCKitDeviceProfileTests: XCTestCase {
    private typealias JSON = [String: Any]

    // MARK: - Profile contents

    func testEnginesAdvertiseDifferentVideoDirectPlay() throws {
        let native = try videoDirectPlay(builder(.avPlayer))
        XCTAssertEqual(native.map { $0["Container"] }, ["mp4,m4v,mov,ts", "mp4,m4v,mov,ts"])
        XCTAssertEqual(native.map { $0["VideoCodec"] }, ["h264", "hevc"])

        let vlc = try videoDirectPlay(builder(.vlcKit))
        XCTAssertEqual(vlc.count, 1)
        XCTAssertEqual(vlc[0]["Container"], "mkv,webm,mp4,m4v,mov,ts,m2ts,avi")
        XCTAssertEqual(vlc[0]["VideoCodec"], "h264,hevc,vp9,av1,mpeg4,mpeg2video")
        XCTAssertEqual(
            vlc[0]["AudioCodec"],
            "aac,mp3,ac3,eac3,dts,truehd,flac,alac,opus,vorbis,pcm_s16le,pcm_s24le")
    }

    /// The A8 has no HEVC decoder, which must not limit a software decoder.
    func testVLCCodecsDoNotDependOnHardwareHEVC() {
        let vlc = DeviceProfileBuilder(
            engine: .vlcKit, generation: .appleTVHD, hardwareHEVC: false)
        XCTAssertTrue(vlc.directPlayVideoCodecs.contains("hevc"))
        XCTAssertFalse(vlc.forEngine(.avPlayer).directPlayVideoCodecs.contains("hevc"))
        XCTAssertTrue(vlc.supportsDirectPlay(container: "MKV"))
        XCTAssertFalse(vlc.forEngine(.avPlayer).supportsDirectPlay(container: "mkv"))
    }

    /// Any profile, level, bit depth or anamorphism condition would make the
    /// server transcode Hi10P H.264, VP9 or AV1.
    func testVLCCodecProfilesOnlyCapTheWidth() throws {
        func properties(_ engine: DeviceProfileEngine) throws -> Set<String> {
            let profiles = try XCTUnwrap(builder(engine).build()["CodecProfiles"] as? [JSON])
            let conditions = profiles.flatMap { $0["Conditions"] as? [JSON] ?? [] }
            return Set(conditions.compactMap { $0["Property"] as? String })
        }
        XCTAssertEqual(try properties(.vlcKit), ["Width"])
        XCTAssertEqual(
            try properties(.avPlayer),
            ["Width", "IsAnamorphic", "VideoProfile", "VideoLevel", "VideoBitDepth"])
    }

    func testVLCEmbedsAllSubtitlesAndNeverBurnsIn() throws {
        let rows = try XCTUnwrap(
            builder(.vlcKit).build()["SubtitleProfiles"] as? [[String: String]])
        func formats(_ method: String) -> [String?] {
            rows.filter { $0["Method"] == method }.map { $0["Format"] }
        }
        XCTAssertEqual(
            formats("Embed"),
            ["ass", "ssa", "srt", "vtt", "subrip", "pgssub", "dvbsub", "dvdsub"])
        XCTAssertEqual(formats("External"), ["srt", "vtt", "ass", "ssa"])
        XCTAssertEqual(rows.count, 12)
    }

    func testProfileNameFollowsTheEngineButKeepsACustomName() {
        let standard = DeviceProfileBuilder.defaultProfileName
        let vlc = DeviceProfileBuilder(engine: .vlcKit)
        XCTAssertEqual(vlc.build()["Name"] as? String, standard + " (VLC)")
        XCTAssertEqual(
            vlc.forEngine(.vlcKit).build()["Name"] as? String, standard + " (VLC)")
        XCTAssertEqual(vlc.forEngine(.avPlayer).build()["Name"] as? String, standard)

        let custom = DeviceProfileBuilder(profileName: "Custom").forEngine(.vlcKit)
        XCTAssertEqual(custom.build()["Name"] as? String, "Custom")
        XCTAssertEqual(DeviceProfileBuilder().engine, .avPlayer)
    }

    // MARK: - Resolution over HTTP

    func testVLCDirectPlaysMKVAndReportsTheSelectedTracks() async throws {
        let (service, server) = try await makeService()
        defer { server.stop() }

        let session = try await service.resolvePlayback(
            PlaybackRequest(
                itemId: "item", audioTrackId: 2, subtitleTrackId: -1, startPositionSeconds: 3,
                engine: .vlcKit))
        XCTAssertEqual(session.playMethod, .directPlay)
        XCTAssertEqual(session.engine, .vlcKit)
        XCTAssertEqual(session.selectedAudioTrackId, 2)
        XCTAssertEqual(session.selectedSubtitleTrackId, -1)
        XCTAssertEqual(session.startPositionSeconds, 3)
        XCTAssertEqual(session.streamURL.path, "/jf/Videos/item/stream")
        XCTAssertEqual(session.audioTracks.map(\.isDefault), [false, true])
        XCTAssertEqual(session.subtitleTracks.map(\.isDefault), [true])
        // Server-relative: must gain the base path and keep its query.
        XCTAssertEqual(
            session.subtitleTracks[0].deliveryURL?.absoluteString,
            server.base + "/Videos/item/src/Subtitles/3/0/Stream.ass?ApiKey=t")

        let info = try body(server, "/jf/Items/item/PlaybackInfo")
        XCTAssertEqual(info["AudioStreamIndex"] as? Int, 2)
        XCTAssertEqual(info["SubtitleStreamIndex"] as? Int, -1)
        XCTAssertEqual(info["StartTimeTicks"] as? Int, 30_000_000)
        let profile = try XCTUnwrap(info["DeviceProfile"] as? JSON)
        XCTAssertEqual(
            profile["Name"] as? String, DeviceProfileBuilder.defaultProfileName + " (VLC)")
        let direct = try XCTUnwrap(profile["DirectPlayProfiles"] as? [[String: String]])
        XCTAssertEqual(direct[0]["Container"], "mkv,webm,mp4,m4v,mov,ts,m2ts,avi")

        await service.reportStarted(session: session)
        let started = try body(server, "/jf/Sessions/Playing")
        XCTAssertEqual(started["AudioStreamIndex"] as? Int, 2)
        XCTAssertEqual(started["SubtitleStreamIndex"] as? Int, -1)
        XCTAssertEqual(started["PlayMethod"] as? String, "DirectPlay")
    }

    /// The same server answer must be judged by the engine that asked, both
    /// through the new entry point and the legacy one.
    func testAVPlayerTranscodesTheSameMKV() async throws {
        let (service, server) = try await makeService()
        defer { server.stop() }

        let resolved = try await service.resolvePlayback(PlaybackRequest(itemId: "item"))
        let legacy = try await service.requestPlayback(
            itemId: "item", audioTrackId: nil, subtitleTrackId: nil, startPositionSeconds: 0)
        for session in [resolved, legacy] {
            XCTAssertEqual(session.playMethod, .transcode)
            XCTAssertEqual(session.engine, .avPlayer)
            XCTAssertEqual(session.streamURL.path, "/jf/videos/item/main.m3u8")
        }

        // "Server default" is expressed by leaving the indices out.
        let info = try body(server, "/jf/Items/item/PlaybackInfo")
        XCTAssertNil(info["AudioStreamIndex"])
        XCTAssertNil(info["SubtitleStreamIndex"])
        await service.reportStarted(session: resolved)
        let started = try body(server, "/jf/Sessions/Playing")
        XCTAssertNil(started["AudioStreamIndex"] as? Int)
        XCTAssertNil(started["SubtitleStreamIndex"] as? Int)
    }

    // MARK: - Compatibility

    func testSessionRoundTripsAndDecodesPayloadsWithoutTheNewKeys() throws {
        let session = PlaybackSession(
            id: "p", itemId: "i", mediaSourceId: "m",
            streamURL: try XCTUnwrap(URL(string: "https://example.com/s")), isTranscoded: false,
            audioTracks: [AudioTrackDescriptor(id: 1, displayTitle: "A", isDefault: true)],
            subtitleTracks: [
                SubtitleTrackDescriptor(
                    id: 2, isForced: true, displayTitle: "S", isDefault: true,
                    deliveryURL: URL(string: "https://example.com/s.srt"))
            ],
            playSessionId: "p", selectedAudioTrackId: 1, selectedSubtitleTrackId: -1,
            engine: .vlcKit)
        let data = try JSONEncoder().encode(session)
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSession.self, from: data), session)

        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? JSON)
        for key in ["selectedAudioTrackId", "selectedSubtitleTrackId", "engine"] {
            XCTAssertNotNil(old.removeValue(forKey: key), key)
        }
        for key in ["audioTracks", "subtitleTracks"] {
            old[key] = try XCTUnwrap(old[key] as? [JSON]).map {
                $0.filter { $0.key != "isDefault" && $0.key != "deliveryURL" }
            }
        }
        let decoded = try JSONDecoder().decode(
            PlaybackSession.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(decoded.engine, .avPlayer)
        XCTAssertNil(decoded.selectedAudioTrackId)
        XCTAssertNil(decoded.selectedSubtitleTrackId)
        XCTAssertEqual(decoded.audioTracks.map(\.isDefault), [false])
        XCTAssertEqual(decoded.subtitleTracks.map(\.isDefault), [false])
        XCTAssertEqual(decoded.subtitleTracks.map(\.isForced), [true])
        XCTAssertNil(decoded.subtitleTracks[0].deliveryURL)
    }

    /// Called through the existential, as the app does.
    func testLegacyConformerReceivesAResolvedRequest() async throws {
        let service: any PlaybackService = LegacyService()
        let session = try await service.resolvePlayback(
            PlaybackRequest(
                itemId: "x", audioTrackId: 4, subtitleTrackId: -1, startPositionSeconds: 9,
                engine: .vlcKit))
        XCTAssertEqual(session.id, "x/4/-1/9.0")
        XCTAssertEqual(session.engine, .avPlayer)
    }

    func testMockKeepsTracksAndEngine() async throws {
        let service: any PlaybackService = MockPlaybackService()
        let session = try await service.resolvePlayback(
            PlaybackRequest(itemId: "x", audioTrackId: 4, subtitleTrackId: -1, engine: .vlcKit))
        XCTAssertEqual(session.selectedAudioTrackId, 4)
        XCTAssertEqual(session.selectedSubtitleTrackId, -1)
        XCTAssertEqual(session.engine, .vlcKit)
    }

    // MARK: - Helpers

    private struct LegacyService: PlaybackService {
        func requestPlayback(
            itemId: String, audioTrackId: Int?, subtitleTrackId: Int?,
            startPositionSeconds: TimeInterval
        ) async throws -> PlaybackSession {
            let tracks = "\(audioTrackId ?? 0)/\(subtitleTrackId ?? 0)"
            return PlaybackSession(
                id: "\(itemId)/\(tracks)/\(startPositionSeconds)", itemId: itemId,
                mediaSourceId: "m", streamURL: URL(fileURLWithPath: "/"), isTranscoded: false,
                playSessionId: "p")
        }
        func reportStarted(session: PlaybackSession) async {}
        func reportProgress(
            session: PlaybackSession, positionSeconds: TimeInterval, isPaused: Bool
        ) async {}
        func reportStopped(session: PlaybackSession, positionSeconds: TimeInterval) async {}
    }

    private struct RunningServer {
        let scripted: ScriptedHTTPServer
        let base: String
        func stop() { scripted.stop() }
    }

    private func builder(_ engine: DeviceProfileEngine) -> DeviceProfileBuilder {
        DeviceProfileBuilder(engine: engine, generation: .appleTV4K, hardwareHEVC: true)
    }

    private func videoDirectPlay(_ builder: DeviceProfileBuilder) throws -> [[String: String]] {
        try XCTUnwrap(builder.build()["DirectPlayProfiles"] as? [[String: String]])
            .filter { $0["Type"] == "Video" }
    }

    private func body(_ server: RunningServer, _ path: String) throws -> JSON {
        let request = try XCTUnwrap(
            server.scripted.requests.first { $0.path.prefix { $0 != "?" } == path }, path)
        XCTAssertEqual(request.method, "POST")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? JSON)
    }

    private func makeService() async throws -> (any PlaybackService, RunningServer) {
        let info = Data(
            #"""
            {"PlaySessionId":"play-1","MediaSources":[{
              "Id":"src","Container":"mkv","SupportsDirectPlay":true,
              "TranscodingUrl":"/videos/item/main.m3u8?x=1",
              "MediaStreams":[
                {"Index":1,"Type":"Audio","Codec":"aac","IsDefault":false},
                {"Index":2,"Type":"Audio","Codec":"dts","IsDefault":true},
                {"Index":3,"Type":"Subtitle","Codec":"ass","IsDefault":true,
                 "IsTextSubtitleStream":true,
                 "DeliveryUrl":"/Videos/item/src/Subtitles/3/0/Stream.ass?ApiKey=t"}
              ]}]}
            """#.utf8)
        let scripted = try ScriptedHTTPServer { request in
            request.path.contains("/PlaybackInfo")
                ? ScriptedHTTPServer.Response(body: info)
                : ScriptedHTTPServer.Response(status: 204, body: Data())
        }
        let base = "http://127.0.0.1:\(try await scripted.start())/jf"
        let server = Server(id: "s", name: "s", url: try XCTUnwrap(URL(string: base)))
        let service = JellyfinPlaybackService(
            http: JellyfinHTTPClient(server: server, accessToken: "token", userId: "user"),
            deviceProfileBuilder: builder(.avPlayer))
        return (service, RunningServer(scripted: scripted, base: base))
    }
}
