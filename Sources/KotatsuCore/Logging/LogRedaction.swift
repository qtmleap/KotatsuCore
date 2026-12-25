import Alamofire
import Foundation

extension AppLogger {
    public static let redactionMask = "REDACTED"

    // MARK: - Names

    /// Names are compared lowercased and without `_` / `-`, so `api_key`,
    /// `ApiKey` and `X-Emby-Token` all match.
    private static let sensitiveNameFragments = [
        "apikey", "token", "secret", "password", "passwd", "authorization",
    ]
    /// Too short to match as a fragment (`tcpwindow`).
    private static let sensitiveExactNames: Set<String> = ["pw", "currentpw", "newpw"]

    /// Whether a query item, header or JSON key of this name holds a credential.
    public static func isSensitiveName(_ name: String) -> Bool {
        var decoded = name
        for _ in 0..<3 {
            guard let next = decoded.removingPercentEncoding, next != decoded else { break }
            decoded = next
        }
        let key = decoded.lowercased().filter { $0 != "_" && $0 != "-" }
        return sensitiveExactNames.contains(key)
            || sensitiveNameFragments.contains { key.contains($0) }
    }

    // MARK: - Patterns

    /// A percent sign, however many times it was itself percent-encoded.
    private static let percent = "%(?:25)*"
    private static let space = #"(?:\s|\#(percent)20)*"#
    /// Optional closing quote of the key, then `=` / `:`, plain or encoded.
    private static let separator =
        #"(?:\\*["']|\#(percent)2[27])?\#(space)(?:[=:]+>?|\#(percent)3[AD])\#(space)"#
        + #"(?:Optional\()?"#

    /// Already masked: stop there only at a structural boundary, so redacting
    /// twice keeps the rest while `Password=REDACTED tail` still masks `tail`.
    private static let masked = "(?:REDACTED|<redacted>)"
    private static let lineBoundary = #"(?=$|[\r\n,}\]]|;(?=$|[\r\n]))"#
    private static let tokenBoundary = #"(?=$|[\r\n,&\s"'<>}\])])"#

    /// Quoted values, spaces included. An unterminated quote (truncated text)
    /// runs to the end. The first form is JSON nested in a JSON string, closed
    /// by a quote carrying the same number of backslashes as the opening one.
    private static let quotedValue =
        #"(\\+)"(?:[\s\S]*?(?<!\\)\2"|[\s\S]*)"#
        + #"|"[^"\\]*+(?:\\[\s\S][^"\\]*+)*+"?"#
        + #"|'[^'\\]*+(?:\\[\s\S][^'\\]*+)*+'?"#
        + #"|\#(percent)22[^\r\n]*?\#(percent)22"#

    /// Credentials that may contain spaces and punctuation. Where an unquoted
    /// one ends is unknowable, so the rest of the line goes with it.
    private static let lineValuePattern =
        #"(?i)((?:(?:authorization|password|passwd)[\w-]*+"#
        + #"|(?:(?<![A-Za-z0-9])|(?<=%[0-9A-F]{2}))(?:current|new)?pw)\#(separator))"#
        + #"(?:\#(masked)\#(lineBoundary)|\#(quotedValue)|(?:true|false|null)\#(lineBoundary)|[^\r\n]+)"#

    /// Opaque keys, which never contain whitespace.
    private static let tokenValuePattern =
        #"(?i)((?:api(?:[_-]|\#(percent)5F|\#(percent)2D)?key|token|secret)[\w-]*+\#(separator))"#
        + #"(?:\#(masked)\#(tokenBoundary)|\#(quotedValue)|[^&\s"'<>]+)"#

    /// Query parameters whose names contain percent-encoding (e.g. `?%61pi_key=SAMPLE`).
    private static let encodedQueryParamRegex = try? NSRegularExpression(
        pattern:
            #"(?i)([?&]|\#(percent)3F|\#(percent)26)([^=&\s"'<>#]*%[0-9A-F]{2}[^=&\s"'<>#]*)(=|\#(percent)3D)([^&\s"'<>#]+)"#
    )

    /// `Bearer x` / `Basic x` without the header name in front of it.
    private static let schemePattern =
        #"(?i)((?<![A-Za-z])(?:bearer|basic)(?:\s|\+|\#(percent)20)+)[^\s"'&<>]+"#

    private static let userInfoPattern = #"(://)[^/\s"'?#]+@"#
    private static let encodedUserInfoPattern =
        #"(?i)(\#(percent)3A(?:\#(percent)2F){2})(?:(?!\#(percent)2F)[^\s"'&/])*?\#(percent)40"#

    // MARK: - Redaction

    /// The URL with credentials, fragment and secret query values removed.
    /// Path and non-sensitive query items are kept as they are.
    public static func redactedURL(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return "<unparseable-url>"
        }
        components.user = nil
        components.password = nil
        components.fragment = nil
        components.percentEncodedQueryItems = components.percentEncodedQueryItems?.map { item in
            // A harmless name can still carry a whole URL with its own key.
            let nested = item.value.map { redactedText($0) != $0 } ?? false
            return nested || isSensitiveName(item.name)
                ? URLQueryItem(name: item.name, value: redactionMask) : item
        }
        return components.string ?? "<unparseable-url>"
    }

    /// Masks secrets inside free-form text the app did not compose itself.
    /// Redact before truncating; safe to apply twice. Errs on the side of masking too much.
    public static func redactedText(_ text: String, mask: String = redactionMask) -> String {
        let maskedEncodedParams = redactEncodedQueryParams(in: text, mask: mask)
        return [
            (userInfoPattern, "$1\(mask)@"),
            (encodedUserInfoPattern, "$1\(mask)%40"),
            (lineValuePattern, "$1\(mask)"),
            (tokenValuePattern, "$1\(mask)"),
            (schemePattern, "$1\(mask)"),
        ].reduce(maskedEncodedParams) { partial, rule in
            partial.replacingOccurrences(
                of: rule.0, with: rule.1, options: .regularExpression)
        }
    }

    private static func redactEncodedQueryParams(in text: String, mask: String) -> String {
        guard text.contains("%"), let regex = encodedQueryParamRegex else { return text }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let name = nsText.substring(with: match.range(at: 2))
            guard isSensitiveName(name) else { continue }
            result.replaceCharacters(in: match.range(at: 4), with: mask)
        }
        return result as String
    }

    // MARK: - Structured diagnostics

    /// Path only: no host, credentials or query. For persistent logs.
    static func endpoint(_ url: URL?) -> String {
        url?.path(percentEncoded: true) ?? "<no-url>"
    }

    /// What went wrong, built only from values this app or the system defines.
    /// Never the error's own description, which can embed response fragments,
    /// URLs or header values.
    static func errorKind(_ error: any Error) -> String {
        switch error {
        case let error as JellyfinAPIError:
            return error.description
        case let error as DecodingError:
            return decodingKind(error)
        case let error as AFError:
            if let underlying = error.underlyingError { return errorKind(underlying) }
        default:
            break
        }
        let bridged = error as NSError
        return "\(bridged.domain)#\(bridged.code)"
    }

    /// Names only what the decoder asked for. Coding paths are left out
    /// because dictionary keys come from the server.
    private static func decodingKind(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, _): return "missing key \(key.stringValue)"
        case .typeMismatch(let type, _): return "type mismatch, expected \(type)"
        case .valueNotFound(let type, _): return "missing value, expected \(type)"
        case .dataCorrupted: return "corrupted data"
        @unknown default: return "unknown decoding error"
        }
    }
}
