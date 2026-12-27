import Foundation

// The individual sections of the DeviceProfile assembled by `build()`.
extension DeviceProfileBuilder {
    // MARK: - DirectPlayProfiles

    func directPlayProfiles() -> [[String: Any]] {
        if engine == .vlcKit { return vlcDirectPlayProfiles() }
        var profiles: [[String: Any]] = []

        // H.264 / AVC direct play — always supported.
        let videoContainers = directPlayContainers.joined(separator: ",")
        profiles.append([
            "Type": "Video",
            "Container": videoContainers,
            "VideoCodec": "h264",
            "AudioCodec": "aac,mp3,ac3,eac3",
        ])

        // HEVC direct play — Apple TV 4K, iPad and iPhone.
        if advertisesHEVC {
            profiles.append([
                "Type": "Video",
                "Container": videoContainers,
                "VideoCodec": "hevc",
                // FLAC/ALAC/OPUS only on newer OS; AVPlayer handles all of
                // these since tvOS 11 / iOS 11.
                "AudioCodec": "aac,mp3,ac3,eac3,flac,alac,opus",
            ])
        }

        // Audio-only.
        profiles.append([
            "Type": "Audio",
            "Container": "mp3,aac,m4a,m4b,flac,alac,wav,mp4",
        ])

        return profiles
    }

    /// One video row covering every combination: libVLC demuxes and decodes
    /// independently, so no codec is tied to a container.
    private func vlcDirectPlayProfiles() -> [[String: Any]] {
        [
            [
                "Type": "Video",
                "Container": directPlayContainers.joined(separator: ","),
                "VideoCodec": directPlayVideoCodecs.joined(separator: ","),
                "AudioCodec": directPlayAudioCodecs.joined(separator: ","),
            ],
            [
                "Type": "Audio",
                "Container": "mp3,aac,m4a,m4b,flac,alac,wav,mp4,opus,ogg",
            ],
        ]
    }

    // MARK: - CodecProfiles

    /// Constraints Jellyfin uses to decide whether direct play is actually
    /// possible for a given media source. These are the guardrails that
    /// prevent the server from handing us content the hardware can't decode.
    func codecProfiles() -> [[String: Any]] {
        if engine == .vlcKit { return vlcCodecProfiles() }
        var profiles: [[String: Any]] = []

        // H.264 constraints: Main / High profile, up to Level 4.2 on A8
        // (1080p60), Level 5.1 everywhere else (4K30 in H.264).
        let h264Level = advertisesHEVC ? "51" : "42"
        profiles.append([
            "Type": "Video",
            "Codec": "h264",
            "Conditions": [
                [
                    "Condition": "NotEquals",
                    "Property": "IsAnamorphic",
                    "Value": "true",
                    "IsRequired": false,
                ],
                [
                    "Condition": "EqualsAny",
                    "Property": "VideoProfile",
                    "Value": "high|main|baseline|constrained baseline",
                    "IsRequired": false,
                ],
                [
                    "Condition": "LessThanEqual",
                    "Property": "VideoLevel",
                    "Value": h264Level,
                    "IsRequired": false,
                ],
                [
                    "Condition": "LessThanEqual",
                    "Property": "Width",
                    "Value": "\(maxResolutionWidth)",
                    "IsRequired": false,
                ],
                [
                    "Condition": "LessThanEqual",
                    "Property": "VideoBitDepth",
                    "Value": "8",
                    "IsRequired": false,
                ],
            ],
        ])

        if advertisesHEVC {
            profiles.append([
                "Type": "Video",
                "Codec": "hevc",
                "Conditions": [
                    [
                        "Condition": "NotEquals",
                        "Property": "IsAnamorphic",
                        "Value": "true",
                        "IsRequired": false,
                    ],
                    [
                        "Condition": "EqualsAny",
                        "Property": "VideoProfile",
                        "Value": "main|main 10",
                        "IsRequired": false,
                    ],
                    [
                        "Condition": "LessThanEqual",
                        "Property": "VideoLevel",
                        "Value": "153",  // HEVC L5.1 (5*30 + 3 = 153) — 4K60
                        "IsRequired": false,
                    ],
                    [
                        "Condition": "LessThanEqual",
                        "Property": "Width",
                        "Value": "\(maxResolutionWidth)",
                        "IsRequired": false,
                    ],
                    [
                        "Condition": "LessThanEqual",
                        "Property": "VideoBitDepth",
                        "Value": "10",
                        "IsRequired": false,
                    ],
                ],
            ])
        }
        // NOTE: We intentionally do NOT add profiles for AV1 or VP9. No
        // current Apple TV hardware-decodes either, and the iOS models that
        // do (A17 Pro / M3 and later, AV1 only) are too narrow a slice to
        // advertise from a static profile. Jellyfin transcodes as needed.

        return profiles
    }

    /// Only the width cap survives, applied to every codec (no `Codec` key).
    /// Profile, level, bit depth and anamorphism limits describe hardware
    /// decoders; repeating them would force a transcode of files such as Hi10P
    /// H.264 that libVLC decodes in software.
    private func vlcCodecProfiles() -> [[String: Any]] {
        [
            [
                "Type": "Video",
                "Conditions": [
                    [
                        "Condition": "LessThanEqual",
                        "Property": "Width",
                        "Value": "\(maxResolutionWidth)",
                        "IsRequired": false,
                    ]
                ],
            ]
        ]
    }

    // MARK: - TranscodingProfiles

    func transcodingProfiles() -> [[String: Any]] {
        var profiles: [[String: Any]] = []

        // HLS in fragmented MP4 (CMAF) — the only HLS shape Apple accepts for
        // HEVC, and the reason this profile is declared first.
        //
        // `Container` on a TranscodingProfile is the *segment* container: the
        // server copies it into the TranscodingUrl as `SegmentContainer`. An
        // HEVC stream remuxed into MPEG-TS violates the HLS authoring spec,
        // and AVFoundation's failure mode for it is silent — the audio track
        // plays while nothing is ever drawn, which is indistinguishable from
        // an audio-only file. Most libraries are HEVC in Matroska, which
        // cannot direct play (see `directPlayContainers`) and therefore takes
        // exactly this path, so the whole library appears to lose video.
        // jellyfin-web guards the same case by keeping HEVC out of its TS
        // profile entirely ("safari doesn't support hevc in TS-HLS").
        //
        // fMP4 also carries FLAC and ALAC, which MPEG-TS cannot, so a remux
        // of those stays a remux instead of falling back to a full transcode.
        //
        // `EnableSubtitlesInManifest` lists every text subtitle in the master
        // playlist, so AVPlayer can offer them even when none was preselected.
        profiles.append([
            "Type": "Video",
            "Container": "mp4",
            "Protocol": "hls",
            "VideoCodec": advertisesHEVC ? "hevc,h264" : "h264",
            "AudioCodec": advertisesHEVC ? "aac,mp3,ac3,eac3,flac,alac" : "aac,mp3,ac3,eac3",
            "Context": "Streaming",
            "EstimateContentLength": false,
            "EnableMpegtsM2TsMode": false,
            "TranscodeSeekInfo": "Auto",
            "CopyTimestamps": false,
            "MinSegments": 2,
            "BreakOnNonKeyFrames": true,
            "EnableSubtitlesInManifest": true,
            "MaxAudioChannels": "6",
        ])

        // HLS in MPEG-TS — H.264 only, kept as the conservative fallback for
        // servers that cannot produce fMP4 segments. H.264 in a transport
        // stream is the one combination every Apple device has played since
        // HLS shipped. It stays H.264-only on purpose: putting HEVC back here
        // is what turned the library audio-only.
        profiles.append([
            "Type": "Video",
            "Container": "ts",
            "Protocol": "hls",
            "VideoCodec": "h264",
            "AudioCodec": "aac,mp3,ac3,eac3",
            "Context": "Streaming",
            "EstimateContentLength": false,
            "EnableMpegtsM2TsMode": false,
            "TranscodeSeekInfo": "Auto",
            "CopyTimestamps": false,
            "MinSegments": 2,
            "BreakOnNonKeyFrames": true,
            "EnableSubtitlesInManifest": true,
            "MaxAudioChannels": "6",
        ])

        // Music transcode fallback.
        profiles.append([
            "Type": "Audio",
            "Container": "aac",
            "AudioCodec": "aac",
            "Context": "Streaming",
            "Protocol": "http",
        ])

        return profiles
    }

    // MARK: - SubtitleProfiles

    /// Wire form of `subtitleSupport`, which holds the policy and its rationale.
    func subtitleProfiles() -> [[String: Any]] {
        subtitleSupport.map { ["Format": $0.format, "Method": $0.method.rawValue] }
    }
}
