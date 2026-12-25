import XCTest
@testable import KotatsuCore

final class DeviceProfileBuilderTests: XCTestCase {

    // MARK: - Generation detection

    func testDetectsAppleTVHD() {
        XCTAssertEqual(DeviceGenerationDetector.detect(identifier: "AppleTV5,3"), .appleTVHD)
    }

    func testDetectsAppleTV4K() {
        XCTAssertEqual(DeviceGenerationDetector.detect(identifier: "AppleTV6,2"), .appleTV4K)
        XCTAssertEqual(DeviceGenerationDetector.detect(identifier: "AppleTV11,1"), .appleTV4K)
        XCTAssertEqual(DeviceGenerationDetector.detect(identifier: "AppleTV14,1"), .appleTV4K)
    }

    func testDetectsSimulator() {
        XCTAssertEqual(DeviceGenerationDetector.detect(identifier: "Simulator(AppleTV6,2)"), .simulator)
    }

    func testDetectsIPad() {
        XCTAssertEqual(DeviceGenerationDetector.detect(identifier: "iPad14,3"), .iPad)
        XCTAssertEqual(DeviceGenerationDetector.detect(identifier: "iPad16,6"), .iPad)
    }

    func testDetectsIPhone() {
        XCTAssertEqual(DeviceGenerationDetector.detect(identifier: "iPhone17,1"), .iPhone)
    }

    /// Regression: iOS identifiers used to fall through to `.unknown`, which
    /// reports `supportsHEVC == false`. Nothing visibly broke — the server just
    /// transcoded HEVC to H.264 for a device that decodes it in hardware, and
    /// capped the result at 1080p / 20 Mbps. Assert the shape of the bug, not
    /// only the fix, so a future `detect` rewrite cannot quietly restore it.
    ///
    /// The limits are literals on purpose: reading them back from the detected
    /// generation would let an iPad misdetected as an iPhone (80 vs 20 Mbps)
    /// agree with itself.
    func testIOSIdentifiersMapToTheirExactGenerationAndLimits() throws {
        let iPad = (generation: DeviceGeneration.iPad, name: "iPad", bitrate: 80_000_000, width: "3840")
        let iPhone = (
            generation: DeviceGeneration.iPhone, name: "iPhone", bitrate: 20_000_000, width: "1920"
        )
        // iPad7,x (A10) and iPhone11,x (A12) are the oldest hardware iOS 17 admits.
        let expectations = [
            ("iPad7,5", iPad), ("iPad7,6", iPad), ("iPad7,11", iPad), ("iPad7,12", iPad),
            ("iPad14,3", iPad),
            ("iPhone11,2", iPhone), ("iPhone11,4", iPhone), ("iPhone11,6", iPhone),
            ("iPhone11,8", iPhone), ("iPhone17,1", iPhone),
        ]
        for (identifier, expected) in expectations {
            let generation = DeviceGenerationDetector.detect(identifier: identifier)
            XCTAssertEqual(generation, expected.generation, identifier)
            XCTAssertTrue(generation.supportsHEVC, "\(identifier) must advertise HEVC")

            let builder = DeviceProfileBuilder(generation: generation, hardwareHEVC: true)
            XCTAssertEqual(builder.deviceName, expected.name, identifier)

            let profile = builder.build()
            XCTAssertEqual(profile["MaxStreamingBitrate"] as? Int, expected.bitrate, identifier)
            XCTAssertEqual(profile["MaxStaticBitrate"] as? Int, expected.bitrate, identifier)

            let codecProfiles = try XCTUnwrap(profile["CodecProfiles"] as? [[String: Any]])
            XCTAssertEqual(codecProfiles.map { $0["Codec"] as? String }, ["h264", "hevc"], identifier)
            for codecProfile in codecProfiles {
                let conditions = try XCTUnwrap(codecProfile["Conditions"] as? [[String: Any]])
                let width = conditions.first { ($0["Property"] as? String) == "Width" }
                XCTAssertEqual(width?["Value"] as? String, expected.width, identifier)
            }
        }
    }

    // MARK: - Apple TV HD — HEVC MUST NOT appear anywhere

    func testAppleTVHDDirectPlayHasNoHEVC() throws {
        let builder = DeviceProfileBuilder(
            generation: .appleTVHD,
            hardwareHEVC: false,
            deviceName: "Apple TV HD",
            deviceId: "test",
            applicationVersion: "1.0.0"
        )
        let profile = builder.build()

        let directPlay = try XCTUnwrap(profile["DirectPlayProfiles"] as? [[String: Any]])
        let codecs = directPlay.compactMap { $0["VideoCodec"] as? String }
        XCTAssertTrue(codecs.contains("h264"))
        XCTAssertFalse(codecs.contains(where: { $0.lowercased().contains("hevc") }),
                       "Apple TV HD must NOT advertise HEVC direct play")

        let h264Entry = try XCTUnwrap(directPlay.first(where: { ($0["VideoCodec"] as? String) == "h264" }))
        let containers = try XCTUnwrap(h264Entry["Container"] as? String)
        XCTAssertFalse(containers.contains("mkv"), "Apple TV HD should avoid MKV containers")
    }

    func testAppleTVHDCodecProfilesHaveNoHEVC() throws {
        let builder = DeviceProfileBuilder(generation: .appleTVHD, hardwareHEVC: false)
        let profile = builder.build()
        let codecProfiles = try XCTUnwrap(profile["CodecProfiles"] as? [[String: Any]])
        let codecs = codecProfiles.compactMap { $0["Codec"] as? String }
        XCTAssertTrue(codecs.contains("h264"))
        XCTAssertFalse(codecs.contains(where: { $0.lowercased().contains("hevc") }))
    }

    func testAppleTVHDBitrateIsCapped() {
        let builder = DeviceProfileBuilder(generation: .appleTVHD, hardwareHEVC: false)
        let profile = builder.build()
        XCTAssertEqual(profile["MaxStreamingBitrate"] as? Int, 20_000_000)
    }

    func testAppleTVHDResolutionCap() throws {
        let builder = DeviceProfileBuilder(generation: .appleTVHD, hardwareHEVC: false)
        let profile = builder.build()
        let codecProfiles = try XCTUnwrap(profile["CodecProfiles"] as? [[String: Any]])
        let h264 = try XCTUnwrap(codecProfiles.first { ($0["Codec"] as? String) == "h264" })
        let conditions = try XCTUnwrap(h264["Conditions"] as? [[String: Any]])
        let widthCondition = try XCTUnwrap(conditions.first { ($0["Property"] as? String) == "Width" })
        XCTAssertEqual(widthCondition["Value"] as? String, "1920")
    }

    /// Belt-and-braces: even if the machine identifier says 4K, if
    /// `VTIsHardwareDecodeSupported` returned false we must not advertise HEVC.
    func testHardwareCheckOverridesGeneration() throws {
        let builder = DeviceProfileBuilder(generation: .appleTV4K, hardwareHEVC: false)
        XCTAssertFalse(builder.advertisesHEVC)
        let profile = builder.build()
        let directPlay = try XCTUnwrap(profile["DirectPlayProfiles"] as? [[String: Any]])
        let codecs = directPlay.compactMap { $0["VideoCodec"] as? String }
        XCTAssertFalse(codecs.contains(where: { $0.lowercased().contains("hevc") }))
    }

    // MARK: - Apple TV 4K — HEVC 10-bit direct play

    func testAppleTV4KDirectPlayHasHEVC() throws {
        let builder = DeviceProfileBuilder(generation: .appleTV4K, hardwareHEVC: true)
        let profile = builder.build()
        let directPlay = try XCTUnwrap(profile["DirectPlayProfiles"] as? [[String: Any]])
        let codecs = directPlay.compactMap { $0["VideoCodec"] as? String }
        XCTAssertTrue(codecs.contains("h264"))
        XCTAssertTrue(codecs.contains("hevc"))

        let hevcEntry = try XCTUnwrap(directPlay.first(where: { ($0["VideoCodec"] as? String) == "hevc" }))
        let containers = try XCTUnwrap(hevcEntry["Container"] as? String)
        XCTAssertTrue(containers.split(separator: ",").contains("mp4"))
        XCTAssertFalse(containers.split(separator: ",").contains("mkv"))

        let codecProfiles = try XCTUnwrap(profile["CodecProfiles"] as? [[String: Any]])
        let hevcCodec = try XCTUnwrap(codecProfiles.first { ($0["Codec"] as? String) == "hevc" })
        let conditions = try XCTUnwrap(hevcCodec["Conditions"] as? [[String: Any]])
        let profileValues = try XCTUnwrap((conditions.first { ($0["Property"] as? String) == "VideoProfile" })?["Value"] as? String)
        XCTAssertTrue(profileValues.contains("main 10"))
        let bitDepth = try XCTUnwrap((conditions.first { ($0["Property"] as? String) == "VideoBitDepth" })?["Value"] as? String)
        XCTAssertEqual(bitDepth, "10")
        let width = try XCTUnwrap((conditions.first { ($0["Property"] as? String) == "Width" })?["Value"] as? String)
        XCTAssertEqual(width, "3840")
    }

    func testAppleTV4KBitrate() {
        let builder = DeviceProfileBuilder(generation: .appleTV4K, hardwareHEVC: true)
        let profile = builder.build()
        XCTAssertEqual(profile["MaxStreamingBitrate"] as? Int, 80_000_000)
    }

    // MARK: - iPad / iPhone

    func testIPadDirectPlayHasHEVC() throws {
        let builder = DeviceProfileBuilder(generation: .iPad, hardwareHEVC: true)
        XCTAssertTrue(builder.advertisesHEVC)
        let profile = builder.build()

        let directPlay = try XCTUnwrap(profile["DirectPlayProfiles"] as? [[String: Any]])
        let codecs = directPlay.compactMap { $0["VideoCodec"] as? String }
        XCTAssertTrue(codecs.contains("hevc"), "iPad decodes HEVC in hardware")

        let codecProfiles = try XCTUnwrap(profile["CodecProfiles"] as? [[String: Any]])
        let hevc = try XCTUnwrap(codecProfiles.first { ($0["Codec"] as? String) == "hevc" })
        let conditions = try XCTUnwrap(hevc["Conditions"] as? [[String: Any]])
        let width = try XCTUnwrap((conditions.first { ($0["Property"] as? String) == "Width" })?["Value"] as? String)
        XCTAssertEqual(width, "3840")
    }

    func testDirectPlayProfilesNeverAdvertiseMatroska() throws {
        for generation in [
            DeviceGeneration.appleTVHD, .appleTV4K, .iPad, .iPhone, .simulator,
        ] {
            let builder = DeviceProfileBuilder(generation: generation, hardwareHEVC: true)
            XCTAssertFalse(builder.directPlayContainers.contains("mkv"))

            let profile = builder.build()
            let directPlay = try XCTUnwrap(profile["DirectPlayProfiles"] as? [[String: Any]])
            for video in directPlay where video["Type"] as? String == "Video" {
                let containers = try XCTUnwrap(video["Container"] as? String)
                XCTAssertFalse(
                    containers.split(separator: ",").contains("mkv"),
                    "\(generation) must let Jellyfin remux or transcode Matroska")
            }
        }
    }

    func testDirectPlayContainerValidationRejectsMatroska() {
        let builder = DeviceProfileBuilder(generation: .iPad, hardwareHEVC: true)
        XCTAssertTrue(builder.supportsDirectPlay(container: "mp4"))
        XCTAssertTrue(builder.supportsDirectPlay(container: "MP4,m4v"))
        XCTAssertFalse(builder.supportsDirectPlay(container: "mkv"))
        XCTAssertFalse(builder.supportsDirectPlay(container: "matroska"))
    }

    func testIPadHEVCDirectPlayRemainsAvailableInMP4() throws {
        let profile = DeviceProfileBuilder(generation: .iPad, hardwareHEVC: true).build()
        let directPlay = try XCTUnwrap(profile["DirectPlayProfiles"] as? [[String: Any]])
        let hevc = try XCTUnwrap(
            directPlay.first { ($0["VideoCodec"] as? String) == "hevc" })
        let containers = try XCTUnwrap(hevc["Container"] as? String)
        XCTAssertTrue(containers.split(separator: ",").contains("mp4"))
        XCTAssertFalse(containers.split(separator: ",").contains("mkv"))
    }

    func testIPadBitrateMatchesAppleTV4K() {
        // The cap doubles as a direct-play gate: dropping it below the Apple TV
        // figure would transcode high-bitrate files the iPad can play as-is.
        let iPad = DeviceProfileBuilder(generation: .iPad, hardwareHEVC: true)
        let tv = DeviceProfileBuilder(generation: .appleTV4K, hardwareHEVC: true)
        XCTAssertEqual(iPad.maxStreamingBitrate, tv.maxStreamingBitrate)
        XCTAssertEqual(iPad.maxStreamingBitrate, 80_000_000)
    }

    func testIPhoneKeepsHEVCButCapsResolution() {
        let builder = DeviceProfileBuilder(generation: .iPhone, hardwareHEVC: true)
        XCTAssertTrue(builder.advertisesHEVC)
        XCTAssertEqual(builder.maxResolutionWidth, 1920)
        XCTAssertEqual(builder.maxStreamingBitrate, 20_000_000)
    }

    /// The hardware gate applies on iOS exactly as it does on Apple TV.
    func testIOSStillHonoursTheHardwareCheck() {
        XCTAssertFalse(DeviceProfileBuilder(generation: .iPad, hardwareHEVC: false).advertisesHEVC)
    }

    func testDeviceNameDefaultsPerGeneration() {
        XCTAssertEqual(DeviceProfileBuilder(generation: .iPad, hardwareHEVC: true).deviceName, "iPad")
        XCTAssertEqual(DeviceProfileBuilder(generation: .iPhone, hardwareHEVC: true).deviceName, "iPhone")
        XCTAssertEqual(DeviceProfileBuilder(generation: .appleTV4K, hardwareHEVC: true).deviceName, "Apple TV")
        // Apple TV HD shares the label so existing sessions are not renamed.
        XCTAssertEqual(DeviceProfileBuilder(generation: .appleTVHD, hardwareHEVC: false).deviceName, "Apple TV")
    }

    func testExplicitDeviceNameOverridesTheDefault() {
        let builder = DeviceProfileBuilder(generation: .iPad, hardwareHEVC: true, deviceName: "Devon の iPad")
        XCTAssertEqual(builder.deviceName, "Devon の iPad")
    }

    /// Every generation must send the same top-level schema; only values differ.
    /// The key list is a literal so a dropped or misspelled key fails here.
    func testEveryGenerationBuildsTheSameTopLevelKeys() {
        let expected: Set<String> = [
            "Name", "MaxStreamingBitrate", "MaxStaticBitrate", "MusicStreamingTranscodingBitrate",
            "TimelineOffsetSeconds", "TranscodingProfiles", "DirectPlayProfiles",
            "ContainerProfiles", "CodecProfiles", "SubtitleProfiles", "ResponseProfiles",
        ]
        let bitrates: [(DeviceGeneration, Int)] = [
            (.appleTVHD, 20_000_000), (.appleTV4K, 80_000_000), (.iPad, 80_000_000),
            (.iPhone, 20_000_000),
        ]
        for (generation, bitrate) in bitrates {
            let profile = DeviceProfileBuilder(generation: generation, hardwareHEVC: true).build()
            XCTAssertEqual(Set(profile.keys), expected, "\(generation)")
            XCTAssertEqual(profile["MaxStreamingBitrate"] as? Int, bitrate, "\(generation)")
            XCTAssertEqual(profile["MaxStaticBitrate"] as? Int, bitrate, "\(generation)")
        }
    }

    func testApplicationVersionDefaultsToTheHostBundleVersion() {
        let bundled =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        XCTAssertEqual(
            DeviceProfileBuilder(generation: .iPad).applicationVersion, bundled ?? "1.0.0")
        XCTAssertEqual(
            DeviceProfileBuilder(generation: .iPad, applicationVersion: "9.8.7").applicationVersion,
            "9.8.7")
    }

    // MARK: - Subtitle profiles

    private static let allGenerations: [DeviceGeneration] = [
        .appleTVHD, .appleTV4K, .iPad, .iPhone, .simulator, .unknown("x"),
    ]

    /// Regression: `vtt`/`srt` used to be offered as `External` first. Nothing
    /// in the app loads a `DeliveryUrl`, so those subtitles never appeared.
    /// The whole ordered list is a literal: order is the server's preference.
    func testSubtitleProfilesDeliverTextInHLSAndBurnInImages() throws {
        let expected = [
            "vtt:Hls", "srt:Hls", "ass:Encode", "ssa:Encode",
            "pgssub:Encode", "dvbsub:Encode", "dvdsub:Encode",
        ]
        for generation in Self.allGenerations {
            let builder = DeviceProfileBuilder(generation: generation, hardwareHEVC: true)
            let subs = try XCTUnwrap(builder.build()["SubtitleProfiles"] as? [[String: Any]])
            let rows = try subs.map {
                "\(try XCTUnwrap($0["Format"] as? String)):\(try XCTUnwrap($0["Method"] as? String))"
            }
            XCTAssertEqual(rows, expected, "\(generation)")
            XCTAssertEqual(subs.first?["Format"] as? String, "vtt", "\(generation)")
            XCTAssertEqual(subs.first?["Method"] as? String, "Hls", "\(generation)")
            XCTAssertFalse(
                subs.contains { $0["Method"] as? String == "External" },
                "\(generation): the app cannot load external subtitle files")
            // The settings screen reads this list; it must describe what is sent.
            XCTAssertEqual(
                builder.subtitleSupport.map { "\($0.format):\($0.method.rawValue)" }, expected)
        }
    }

    /// Checked on the serialised PlaybackInfo body, where the flag has to be a
    /// JSON boolean on every HLS profile and only there.
    func testHLSTranscodingProfilesListSubtitlesInTheManifest() throws {
        for generation in Self.allGenerations {
            let request = PlaybackInfoRequest(
                itemId: "i", userId: "u", maxStreamingBitrate: 1,
                deviceProfile: DeviceProfileBuilder(generation: generation, hardwareHEVC: true)
                    .build(),
                audioStreamIndex: nil, subtitleStreamIndex: nil)
            let data = try XCTUnwrap(try request.bodyData())
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let profile = try XCTUnwrap(body["DeviceProfile"] as? [String: Any])
            let transcoding = try XCTUnwrap(profile["TranscodingProfiles"] as? [[String: Any]])

            let hls = transcoding.filter { $0["Protocol"] as? String == "hls" }
            XCTAssertEqual(hls.compactMap { $0["Container"] as? String }, ["mp4", "ts"])
            for entry in hls {
                XCTAssertEqual(
                    entry["EnableSubtitlesInManifest"] as? Bool, true,
                    "\(generation) \(entry["Container"] ?? "")")
            }
            for entry in transcoding where entry["Protocol"] as? String != "hls" {
                XCTAssertNil(entry["EnableSubtitlesInManifest"], "\(generation): no manifest")
            }
        }
    }

    // MARK: - PlaybackInfo request body

    func testPlaybackInfoBodySerialises() throws {
        let builder = DeviceProfileBuilder(generation: .appleTV4K, hardwareHEVC: true)
        let profile = builder.build()
        let body: [String: Any] = [
            "DeviceProfile": profile,
            "UserId": "u",
            "MaxStreamingBitrate": builder.maxStreamingBitrate,
            "StartTimeTicks": 0,
            "AutoOpenLiveStream": true
        ]
        let data = try JSONSerialization.data(withJSONObject: body, options: [])
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["MaxStreamingBitrate"] as? Int, 80_000_000)
        let dp = try XCTUnwrap(obj["DeviceProfile"] as? [String: Any])
        // Asserted against the builder rather than a literal: the default is
        // platform-derived ("Jellyfin tvOS" / "Jellyfin iOS"), and this suite
        // also runs on macOS. What matters is that it reaches the payload.
        XCTAssertEqual(dp["Name"] as? String, builder.profileName)
    }

    func testExplicitProfileNameReachesTheProfile() {
        let builder = DeviceProfileBuilder(
            generation: .iPad, hardwareHEVC: true, profileName: "Jellyfin iOS")
        XCTAssertEqual(builder.build()["Name"] as? String, "Jellyfin iOS")
    }

    // MARK: - TranscodingProfiles — HEVC must never land in MPEG-TS

    /// Regression: the HEVC transcoding profile used to declare
    /// `Container: "ts"`, so the server remuxed HEVC into MPEG-TS segments.
    /// Apple's HLS authoring spec requires fragmented MP4 for HEVC, and
    /// AVFoundation fails silently — audio plays, no frame is ever drawn.
    /// Since Matroska cannot direct play, nearly every HEVC file in a library
    /// took that path and looked audio-only.
    func testTranscodingProfilesNeverPutHEVCInMpegTS() throws {
        for generation in [
            DeviceGeneration.appleTVHD, .appleTV4K, .iPad, .iPhone, .simulator,
        ] {
            let profile = DeviceProfileBuilder(generation: generation, hardwareHEVC: true).build()
            let transcoding = try XCTUnwrap(profile["TranscodingProfiles"] as? [[String: Any]])
            for entry in transcoding where entry["Type"] as? String == "Video" {
                let container = try XCTUnwrap(entry["Container"] as? String)
                guard container == "ts" else { continue }
                let codecs = (entry["VideoCodec"] as? String ?? "").split(separator: ",")
                XCTAssertFalse(
                    codecs.contains("hevc"),
                    "\(generation): HEVC in MPEG-TS plays audio only on Apple platforms")
                // MPEG-TS cannot carry these either — declaring them makes the
                // server copy an audio track the segment container drops.
                let audio = (entry["AudioCodec"] as? String ?? "").split(separator: ",")
                XCTAssertFalse(audio.contains("flac"), "\(generation): FLAC cannot ride in MPEG-TS")
                XCTAssertFalse(audio.contains("alac"), "\(generation): ALAC cannot ride in MPEG-TS")
            }
        }
    }

    /// HEVC-capable devices must still be offered an HEVC remux target —
    /// dropping it entirely would transcode every HEVC file to H.264. The
    /// fMP4 profile also has to come first, because Jellyfin walks the list
    /// in order and the MPEG-TS fallback would otherwise win.
    func testHEVCCapableDevicesGetFragmentedMP4First() throws {
        for generation in [DeviceGeneration.appleTV4K, .iPad, .iPhone] {
            let profile = DeviceProfileBuilder(generation: generation, hardwareHEVC: true).build()
            let transcoding = try XCTUnwrap(profile["TranscodingProfiles"] as? [[String: Any]])
            let video = transcoding.filter { $0["Type"] as? String == "Video" }
            let first = try XCTUnwrap(video.first)
            XCTAssertEqual(first["Container"] as? String, "mp4", "\(generation)")
            XCTAssertEqual(first["Protocol"] as? String, "hls", "\(generation)")
            let codecs = (first["VideoCodec"] as? String ?? "").split(separator: ",")
            XCTAssertTrue(codecs.contains("hevc"), "\(generation) decodes HEVC in hardware")
            XCTAssertTrue(codecs.contains("h264"), "\(generation) still needs an H.264 target")
        }
    }

    /// Apple TV HD has no HEVC decoder, so its fMP4 profile must stay H.264 —
    /// the container fix must not smuggle HEVC in through the new profile.
    func testAppleTVHDTranscodingProfilesHaveNoHEVC() throws {
        let profile = DeviceProfileBuilder(generation: .appleTVHD, hardwareHEVC: false).build()
        let transcoding = try XCTUnwrap(profile["TranscodingProfiles"] as? [[String: Any]])
        for entry in transcoding where entry["Type"] as? String == "Video" {
            let codecs = entry["VideoCodec"] as? String ?? ""
            XCTAssertFalse(
                codecs.lowercased().contains("hevc"),
                "Apple TV HD cannot decode HEVC in hardware")
        }
    }
}
