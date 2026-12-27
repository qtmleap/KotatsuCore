import Foundation

/// The player that will consume the stream, which decides what the server may
/// hand over untouched.
public enum DeviceProfileEngine: String, Sendable, Codable, Hashable, CaseIterable {
    /// AVFoundation: MP4-family containers and hardware codecs only.
    case avPlayer
    /// libVLC: demuxes and software-decodes nearly everything itself.
    case vlcKit
}

/// Builds a DeviceProfile dictionary that mirrors the schema Jellyfin expects
/// at `/Items/{id}/PlaybackInfo`. Output is a plain `[String: Any]` because
/// the Jellyfin schema is large and mostly optional; sending only the fields
/// we care about is intentional.
public struct DeviceProfileBuilder: Sendable {
    public var generation: DeviceGeneration
    /// Runtime VideoToolbox HEVC check result. Injectable for tests.
    public var hardwareHEVC: Bool
    public var deviceName: String
    public var deviceId: String
    public var applicationVersion: String
    /// The DeviceProfile's `Name`, which is how the server labels this client
    /// in its playback logs.
    public var profileName: String
    /// Switching engines also switches the default `profileName`; a custom one
    /// is left alone.
    public var engine: DeviceProfileEngine {
        didSet {
            let vlcName = Self.defaultProfileName + Self.vlcNameSuffix
            switch engine {
            case .avPlayer: if profileName == vlcName { profileName = Self.defaultProfileName }
            case .vlcKit: if profileName == Self.defaultProfileName { profileName = vlcName }
            }
        }
    }

    private static let vlcNameSuffix = " (VLC)"

    public init(
        generation: DeviceGeneration = DeviceGenerationDetector.detect(),
        hardwareHEVC: Bool = DeviceGenerationDetector.hardwareSupportsHEVC(),
        deviceName: String? = nil,
        deviceId: String = DeviceProfileBuilder.persistentDeviceId(),
        applicationVersion: String = JellyfinCredentials.bundleShortVersion(),
        profileName: String = DeviceProfileBuilder.defaultProfileName
    ) {
        self.generation = generation
        self.hardwareHEVC = hardwareHEVC
        self.deviceName = deviceName ?? generation.defaultDeviceName
        self.deviceId = deviceId
        self.applicationVersion = applicationVersion
        self.profileName = profileName
        self.engine = .avPlayer
    }

    /// `engine` has no default so that `DeviceProfileBuilder()` stays
    /// unambiguous.
    public init(
        engine: DeviceProfileEngine,
        generation: DeviceGeneration = DeviceGenerationDetector.detect(),
        hardwareHEVC: Bool = DeviceGenerationDetector.hardwareSupportsHEVC(),
        deviceName: String? = nil
    ) {
        self = DeviceProfileBuilder(
            generation: generation, hardwareHEVC: hardwareHEVC, deviceName: deviceName
        ).forEngine(engine)
    }

    /// The same device identity with the capabilities of `engine`.
    public func forEngine(_ engine: DeviceProfileEngine) -> DeviceProfileBuilder {
        var copy = self
        copy.engine = engine
        return copy
    }

    /// Default DeviceProfile `Name` for the running build.
    ///
    /// The compile-time platform is the right signal here, and the only place
    /// in this type where it is. HEVC support depends on the actual silicon and
    /// so has to be sniffed at runtime; which OS the binary targets is settled
    /// at build time and stays correct in the simulator, where `hw.machine`
    /// reports the host Mac rather than the simulated device.
    public static var defaultProfileName: String {
        #if os(tvOS)
            return "Jellyfin tvOS"
        #elseif os(iOS)
            return "Jellyfin iOS"
        #else
            return "Jellyfin"
        #endif
    }

    /// A stable device identifier persisted in UserDefaults. Jellyfin uses
    /// this for session tracking and "This device" style UI in the server
    /// dashboard.
    ///
    /// The key still says `tvos` for a reason: changing it would orphan the
    /// identifier every existing Apple TV install has already registered, and
    /// each one would reappear in the server dashboard as a second device. The
    /// iOS build gets its own value regardless — app containers do not share
    /// UserDefaults — so there is nothing to disambiguate here.
    public static func persistentDeviceId() -> String {
        let key = "app.jellyfin.tvos.deviceId"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let generated = UUID().uuidString
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    /// Final HEVC gate — both the machine ID AND the VideoToolbox check must
    /// agree. Belt AND braces.
    public var advertisesHEVC: Bool { generation.supportsHEVC && hardwareHEVC }

    public var maxStreamingBitrate: Int { generation.maxStreamingBitrate }
    public var maxResolutionWidth: Int { generation.maxResolutionWidth }

    // MARK: - Public capability views

    /// Video codecs this client will Direct Play without asking the server
    /// to transcode. HEVC is added only when the machine ID + the runtime
    /// VideoToolbox check both confirm hardware decode. libVLC falls back to
    /// software decoding, so its list does not depend on the hardware.
    public var directPlayVideoCodecs: [String] {
        if engine == .vlcKit {
            return ["h264", "hevc", "vp9", "av1", "mpeg4", "mpeg2video"]
        }
        var out = ["h264"]
        if advertisesHEVC { out.append("hevc") }
        return out
    }

    /// Audio codecs paired with the above video codecs.
    public var directPlayAudioCodecs: [String] {
        if engine == .vlcKit {
            return [
                "aac", "mp3", "ac3", "eac3", "dts", "truehd", "flac", "alac", "opus", "vorbis",
                "pcm_s16le", "pcm_s24le",
            ]
        }
        return advertisesHEVC
            ? ["aac", "mp3", "ac3", "eac3", "flac", "alac", "opus"]
            : ["aac", "mp3", "ac3", "eac3"]
    }

    /// Containers the engine can consume directly. Matroska is intentionally
    /// absent for AVPlayer even when the device decodes HEVC: AVFoundation
    /// supports the codec in MP4-family containers, but not the MKV container
    /// itself.
    public var directPlayContainers: [String] {
        switch engine {
        case .avPlayer: return ["mp4", "m4v", "mov", "ts"]
        case .vlcKit: return ["mkv", "webm", "mp4", "m4v", "mov", "ts", "m2ts", "avi"]
        }
    }

    public func supportsDirectPlay(container: String) -> Bool {
        let containers = container.lowercased().split(separator: ",")
        return containers.contains { directPlayContainers.contains(String($0)) }
    }

    /// Subtitle formats declared in the DeviceProfile, in preference order,
    /// paired with how the server should deliver them.
    ///
    /// `External` is deliberately absent for AVPlayer: it makes the server hand
    /// back a `DeliveryUrl` the client must load itself, which AVPlayer cannot,
    /// so the subtitle would silently never appear. With `Hls` the server
    /// converts text subtitles to WebVTT renditions in the manifest. Anything it
    /// cannot deliver that way, image-based formats included, is burned in.
    ///
    /// libVLC renders embedded tracks itself, image-based ones included, and
    /// can attach the `deliveryURL` of an external text track.
    public var subtitleSupport: [SubtitleProfileDescriptor] {
        if engine == .vlcKit {
            let embedded = ["ass", "ssa", "srt", "vtt", "subrip", "pgssub", "dvbsub", "dvdsub"]
            let external = ["srt", "vtt", "ass", "ssa"]
            return embedded.map { .init(format: $0, method: .embed) }
                + external.map { .init(format: $0, method: .external) }
        }
        return [
            .init(format: "vtt", method: .hls),
            .init(format: "srt", method: .hls),
            .init(format: "ass", method: .encode),
            .init(format: "ssa", method: .encode),
            .init(format: "pgssub", method: .encode),
            .init(format: "dvbsub", method: .encode),
            .init(format: "dvdsub", method: .encode),
        ]
    }

    // MARK: - Build

    public func build() -> [String: Any] {
        [
            "Name": profileName,
            "MaxStreamingBitrate": maxStreamingBitrate,
            "MaxStaticBitrate": maxStreamingBitrate,
            "MusicStreamingTranscodingBitrate": 384_000,
            "TimelineOffsetSeconds": 5,
            "TranscodingProfiles": transcodingProfiles(),
            "DirectPlayProfiles": directPlayProfiles(),
            "ContainerProfiles": [],
            "CodecProfiles": codecProfiles(),
            "SubtitleProfiles": subtitleProfiles(),
            "ResponseProfiles": [],
        ]
    }
}
