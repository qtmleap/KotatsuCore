import Foundation

public enum JellyfinAPIError: Error, Sendable, CustomStringConvertible {
    case invalidURL
    case unauthorized
    case forbidden
    case notFound
    case rateLimited
    case server(status: Int, body: String?)
    case decoding(underlying: String)
    case transport(underlying: String)
    case invalidResponse
    case missingField(String)

    /// Safe to log: never includes the response body.
    public var description: String {
        switch self {
        case .invalidURL: return "Invalid URL"
        case .unauthorized: return "Unauthorized (401)"
        case .forbidden: return "Forbidden (403)"
        case .notFound: return "Not Found (404)"
        case .rateLimited: return "Rate Limited (429)"
        case .server(let status, _): return "Server error (\(status))"
        case .decoding(let underlying):
            return "Decoding error: \(AppLogger.redactedText(underlying))"
        case .transport(let underlying):
            return "Transport error: \(AppLogger.redactedText(underlying))"
        case .invalidResponse: return "Invalid response"
        case .missingField(let name): return "Missing required field: \(name)"
        }
    }

    /// Whether repeating the same request may succeed. Everything else is the
    /// server's final answer, or a response this client cannot read.
    public var isTransient: Bool {
        switch self {
        case .transport, .rateLimited: return true
        case .server(let status, _): return status == 408 || status >= 500
        case .invalidURL, .unauthorized, .forbidden, .notFound, .decoding, .invalidResponse,
            .missingField:
            return false
        }
    }

    static func fromStatus(_ status: Int, body: String?) -> JellyfinAPIError {
        switch status {
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404: return .notFound
        case 429: return .rateLimited
        default: return .server(status: status, body: body)
        }
    }
}
