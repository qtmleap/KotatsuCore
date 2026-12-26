import Foundation
import JellyfinSDK

/// Turns what a person types or pastes as "server address" into base URLs.
/// Which addresses are valid, and which may be tried without TLS, is up to
/// `JellyfinServerURL`.
public enum ServerURLNormalizer {
    /// Base URLs worth probing, in order. An explicit scheme is respected as
    /// is. Without one, `https` is tried, followed by `http` only for local or
    /// private hosts, so a password never crosses the internet in plain text.
    /// Empty when the input cannot be a Jellyfin address.
    public static func candidateURLs(for rawInput: String) -> [URL] {
        (try? JellyfinServerURL.candidateURLs(for: rawInput)) ?? []
    }

    /// The single base URL for `rawInput`, using `defaultScheme` when the input
    /// names none. `nil` when that scheme is not a candidate, such as `http` for
    /// a public host.
    public static func normalize(_ rawInput: String, defaultScheme: String = "https") -> URL? {
        let candidates = candidateURLs(for: rawInput)
        let namesScheme = rawInput.prefix { $0 != "?" && $0 != "#" }.contains("://")
        return namesScheme ? candidates.first : candidates.first { $0.scheme == defaultScheme }
    }
}
