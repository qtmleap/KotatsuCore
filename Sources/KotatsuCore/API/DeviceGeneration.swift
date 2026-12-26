import Foundation

#if canImport(VideoToolbox)
    import VideoToolbox
#endif
#if canImport(CoreMedia)
    import CoreMedia
#endif

/// Detected hardware family used to shape the DeviceProfile sent to
/// Jellyfin's `/Items/{id}/PlaybackInfo` endpoint.
///
/// This is deliberately conservative:
///
/// * `.appleTVHD` (Apple TV HD / A8, `AppleTV5,3`) has NO hardware HEVC
///   decoder. Advertising HEVC direct play here causes green-screen / audio-
///   only playback because the A8 CPU cannot software-decode 1080p HEVC in
///   real time. This is exactly the bug that plagues Swiftfin on Apple TV HD.
///
/// * `.appleTV4K` (`AppleTV6,2` and later — A10X, A12, A15, ...) has full
///   HEVC 10-bit and (on newer models) Dolby Vision support. Direct play up
///   to 4K HEVC Main10 is safe.
///
/// * `.iPad` / `.iPhone` always decode HEVC in silicon. The deployment target
///   is iOS 17, whose oldest hardware is the A10 iPad (iPad 6th/7th gen) and
///   the A12 iPhone (XS/XR). Every chip from the A9 on has a hardware HEVC
///   decoder, so there is no Apple-TV-HD shaped trap on this side. Letting
///   them fall through to `.unknown` instead is a silent regression rather
///   than a visible one: playback still works, but the server burns CPU on a
///   pointless H.264 transcode and caps the result at 1080p / 20 Mbps.
///
/// * `.simulator` and `.unknown` fall through the same "assume the worst"
///   path as the A8 to avoid surprises. Simulators cannot decode HEVC via
///   VideoToolbox in the same way real hardware does.
public enum DeviceGeneration: Sendable, Equatable {
    case appleTVHD  // AppleTV5,3 – A8
    case appleTV4K  // AppleTV6,2, AppleTV11,1 and newer
    case iPad  // iPadN,X running iPadOS 17 — A10 or newer
    case iPhone  // iPhoneN,X running iOS 17 — A12 or newer
    case simulator
    case unknown(String)

    public var supportsHEVC: Bool {
        switch self {
        case .appleTV4K, .iPad, .iPhone: return true
        case .appleTVHD, .simulator, .unknown: return false
        }
    }

    /// Maximum streaming bitrate to advertise to the server in bits/second.
    /// Kept conservative: even on 4K we cap around 80 Mbps so the server
    /// picks a sane transcode target when direct play cannot happen.
    ///
    /// iPad sits at the Apple TV 4K figure on purpose. This number doubles as
    /// a direct-play gate — a file above the cap gets transcoded even when the
    /// codec itself is supported — so lowering it "to be kind to the battery"
    /// would hand back the very transcode this type exists to avoid. iPhone is
    /// capped lower because a 1080p-class panel cannot show the difference.
    public var maxStreamingBitrate: Int {
        switch self {
        case .appleTV4K, .iPad: return 80_000_000
        case .iPhone: return 20_000_000
        case .appleTVHD, .simulator, .unknown: return 20_000_000
        }
    }

    /// Maximum resolution (long edge) we want to receive.
    public var maxResolutionWidth: Int {
        switch self {
        case .appleTV4K, .iPad: return 3840
        case .iPhone: return 1920
        case .appleTVHD, .simulator, .unknown: return 1920
        }
    }

    /// Label sent as `Device=` in the Jellyfin auth header — the name the
    /// server dashboard shows for this session.
    ///
    /// Both Apple TV models deliberately share one label. Every existing
    /// install has already registered itself as "Apple TV", and splitting the
    /// label by generation would rename all of those sessions in place for no
    /// functional gain.
    public var defaultDeviceName: String {
        switch self {
        case .appleTVHD, .appleTV4K: return "Apple TV"
        case .iPad: return "iPad"
        case .iPhone: return "iPhone"
        case .simulator, .unknown:
            #if os(tvOS)
                return "Apple TV"
            #elseif os(iOS)
                return "iOS Device"
            #else
                return "Apple Device"
            #endif
        }
    }
}

@available(*, deprecated, renamed: "DeviceGeneration")
public typealias AppleTVGeneration = DeviceGeneration

public enum DeviceGenerationDetector {
    /// Read `hw.machine` (real hardware) or fall back to `hw.model` (simulator).
    public static func machineIdentifier() -> String {
        var size: size_t = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        if size > 0 {
            var buffer = [UInt8](repeating: 0, count: size)
            buffer.withUnsafeMutableBytes { rawBuffer in
                _ = sysctlbyname("hw.machine", rawBuffer.baseAddress, &size, nil, 0)
            }
            // Trim trailing null bytes.
            if let end = buffer.firstIndex(of: 0) {
                buffer.removeSubrange(end..<buffer.count)
            }
            let identifier = String(decoding: buffer, as: UTF8.self)
            if !identifier.isEmpty { return identifier }
        }
        // Simulator path.
        if let simModel = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return "Simulator(\(simModel))"
        }
        return "Unknown"
    }

    public static func detect(identifier: String = machineIdentifier()) -> DeviceGeneration {
        if identifier.hasPrefix("Simulator") { return .simulator }
        // Real Apple TV identifiers
        // AppleTV5,3 = Apple TV HD (A8, 2015)
        // AppleTV6,2 = Apple TV 4K 1st gen (A10X, 2017)
        // AppleTV11,1 = Apple TV 4K 2nd gen (A12, 2021)
        // AppleTV14,1 = Apple TV 4K 3rd gen (A15, 2022)
        if identifier == "AppleTV5,3" { return .appleTVHD }
        if identifier.hasPrefix("AppleTV") {
            // Any AppleTVN,X where N >= 6 is a 4K model.
            let stripped = identifier.dropFirst("AppleTV".count)
            let major = stripped.split(separator: ",").first.map { String($0) } ?? ""
            if let n = Int(major), n >= 6 { return .appleTV4K }
        }
        // iOS hardware. No generation gate is needed the way it is on Apple TV:
        // the iOS 17 deployment target already excludes every model that lacks
        // a hardware HEVC decoder, so anything reaching this line can decode it.
        // `hardwareSupportsHEVC()` still has the final say in `advertisesHEVC`.
        if identifier.hasPrefix("iPad") { return .iPad }
        if identifier.hasPrefix("iPhone") { return .iPhone }
        return .unknown(identifier)
    }

    /// Runtime check that the hardware actually reports a HEVC decoder.
    /// Combined with the machine ID this is our belt-and-braces defence
    /// against advertising direct play on hardware that will fall back to
    /// software decoding.
    public static func hardwareSupportsHEVC() -> Bool {
        #if canImport(VideoToolbox) && canImport(CoreMedia)
            if #available(tvOS 11.0, iOS 11.0, macOS 10.13, *) {
                return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
            }
            return false
        #else
            return false
        #endif
    }
}

/// A single row in `DeviceProfileBuilder.subtitleSupport` — the subtitle
/// format we advertise plus the delivery method the player needs for it.
public struct SubtitleProfileDescriptor: Sendable, Hashable {
    public enum Method: String, Sendable, Hashable {
        case external = "External"
        case hls = "Hls"
        case encode = "Encode"
        case embed = "Embed"

        public var displayName: String {
            switch self {
            case .external: return "External"
            case .hls: return "HLS"
            case .encode: return "Burn-in"
            case .embed: return "Embedded"
            }
        }
    }
    public let format: String
    public let method: Method
    public init(format: String, method: Method) {
        self.format = format
        self.method = method
    }
}
