import Foundation

/// Turns what a person types or pastes as "server address" into base URLs.
public enum ServerURLNormalizer {
    /// Base URLs worth probing, in order. An explicit scheme is respected as
    /// is; without one, `https` comes before `http`. Empty when the input
    /// cannot be a Jellyfin address.
    public static func candidateURLs(for rawInput: String) -> [URL] {
        guard let input = sanitized(rawInput) else { return [] }
        if input.contains("://") { return baseURL(from: input).map { [$0] } ?? [] }
        return ["https", "http"].compactMap { baseURL(from: "\($0)://\(input)") }
    }

    /// The single base URL for `rawInput`, using `defaultScheme` when the input
    /// names none.
    public static func normalize(_ rawInput: String, defaultScheme: String = "https") -> URL? {
        guard let input = sanitized(rawInput) else { return nil }
        return baseURL(from: input.contains("://") ? input : "\(defaultScheme)://\(input)")
    }

    private static func sanitized(_ rawInput: String) -> String? {
        let input = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard !input.isEmpty, input.rangeOfCharacter(from: forbidden) == nil else { return nil }
        // Query and fragment ("/web/#/home") belong to the web client's page.
        return input.firstIndex { $0 == "?" || $0 == "#" }.map { String(input[..<$0]) } ?? input
    }

    private static func baseURL(from string: String) -> URL? {
        guard var components = URLComponents(string: string),
            let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
            components.user == nil, components.password == nil,
            let host = components.encodedHost?.lowercased(), isValidHost(host),
            hasValidPort(string, parsed: components.port),
            ServerScope.isSafePath(components.percentEncodedPath)
        else { return nil }
        components.scheme = scheme
        components.encodedHost = host
        components.percentEncodedPath = strippingWebClient(components.percentEncodedPath)
        return components.url
    }

    /// Rejects empty labels and escapes; `URLComponents` has already checked
    /// the characters and converted international names to Punycode.
    private static func isValidHost(_ host: String) -> Bool {
        if host.hasPrefix("[") { return host.count > 2 && host.hasSuffix("]") }
        guard !host.contains("%") else { return false }
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                && $0.contains { $0.isLetter || $0.isNumber }
        }
    }

    /// `URLComponents` accepts any integer and treats "host:" as "no port".
    /// The latter also catches scheme-like input such as "javascript:".
    private static func hasValidPort(_ string: String, parsed port: Int?) -> Bool {
        if let port { return (1...65_535).contains(port) }
        let authority = string.drop { $0 != ":" }.dropFirst(3).prefix { $0 != "/" }
        return !authority.hasSuffix(":")
    }

    /// Drops the bundled web client's page, keeping a reverse-proxy subpath:
    /// "/jellyfin/web/index.html" becomes "/jellyfin".
    private static func strippingWebClient(_ path: String) -> String {
        let trimmed = ServerScope.trimmedBasePath(path)
        for suffix in ["/web/index.html", "/web"] where trimmed.lowercased().hasSuffix(suffix) {
            return ServerScope.trimmedBasePath(String(trimmed.dropLast(suffix.count)))
        }
        return trimmed
    }
}
