import Foundation

/// Resolves the URL strings Jellyfin embeds in PlaybackInfo responses
/// (`TranscodingUrl`, `DeliveryUrl`). They are normally server-relative
/// ("/videos/...") and omit the server's base path; absolute URLs are rare but
/// supported.
enum ServerRelativeURL {
    static func resolve(_ raw: String, against serverURL: URL) throws -> URL {
        if isAbsoluteHTTP(raw) {
            guard let url = URL(string: raw) else { throw JellyfinAPIError.invalidURL }
            return url
        }
        guard var comps = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else {
            throw JellyfinAPIError.invalidURL
        }
        var basePath = comps.percentEncodedPath
        if basePath.hasSuffix("/") { basePath.removeLast() }
        let parts = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(parts[0])
        // The `percentEncoded*` setters trap on a character that is illegal in
        // that component, so escape whatever the server left raw first.
        comps.percentEncodedPath =
            basePath
            + escapingInvalid(path.hasPrefix("/") ? path : "/" + path, allowed: .urlPathAllowed)
        comps.percentEncodedQuery =
            parts.count > 1 ? escapingInvalid(String(parts[1]), allowed: .urlQueryAllowed) : nil
        comps.fragment = nil
        guard let url = comps.url else { throw JellyfinAPIError.invalidURL }
        return url
    }

    /// A relative path may itself start with "http", as in `http_sub.vtt`.
    private static func isAbsoluteHTTP(_ raw: String) -> Bool {
        guard let comps = URLComponents(string: raw), let scheme = comps.scheme?.lowercased()
        else { return false }
        return (scheme == "http" || scheme == "https") && !(comps.host ?? "").isEmpty
    }

    /// Percent-encodes everything outside `allowed` while keeping valid `%XX`
    /// escapes as they are, so an already-encoded string is not encoded twice.
    private static func escapingInvalid(_ raw: String, allowed: CharacterSet) -> String {
        let bytes = Array(raw.utf8)
        func isHexDigit(at index: Int) -> Bool {
            index < bytes.count && Character(UnicodeScalar(bytes[index])).isHexDigit
        }
        var out = ""
        for (i, byte) in bytes.enumerated() {
            let scalar = UnicodeScalar(byte)
            let isEscape = scalar == "%" && isHexDigit(at: i + 1) && isHexDigit(at: i + 2)
            if isEscape || (scalar.isASCII && allowed.contains(scalar)) {
                out.unicodeScalars.append(scalar)
            } else {
                out += String(format: "%%%02X", Int(byte))
            }
        }
        return out
    }
}
