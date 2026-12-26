import Alamofire
import Foundation
import JellyfinSDK

extension AppLogger {
    public static let redactionMask = JellyfinLogRedactor.mask

    /// Whether a query item, header or JSON key of this name holds a credential.
    public static func isSensitiveName(_ name: String) -> Bool {
        JellyfinLogRedactor.isSensitiveName(name)
    }

    /// The URL with credentials, fragment and secret query values removed.
    /// Path and non-sensitive query items are kept as they are.
    public static func redactedURL(_ url: URL) -> String {
        JellyfinLogRedactor.redactedURL(url)
    }

    /// Masks secrets inside free-form text the app did not compose itself.
    /// Redact before truncating; safe to apply twice. Errs on the side of masking too much.
    public static func redactedText(_ text: String, mask: String = redactionMask) -> String {
        let redacted = JellyfinLogRedactor.redactedText(text)
        guard mask != redactionMask else { return redacted }
        return redacted.replacingOccurrences(of: redactionMask, with: mask)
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
