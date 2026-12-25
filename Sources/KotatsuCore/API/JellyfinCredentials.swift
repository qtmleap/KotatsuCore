import Alamofire
import Foundation
import os

/// The set of dynamic values needed to construct a Jellyfin
/// `Authorization: MediaBrowser ...` header. Mutable so we can swap the
/// access token in place after a Quick Connect authentication succeeds.
public struct JellyfinCredentials: Sendable {
    public var server: Server
    public var accessToken: String?
    public var userId: String?
    public var deviceId: String
    public var deviceName: String
    public var clientName: String
    public var clientVersion: String

    /// Name reported as `Device=` in the auth header, derived from the running
    /// hardware. Jellyfin shows it in the dashboard's session list.
    public static var defaultDeviceName: String {
        DeviceGenerationDetector.detect().defaultDeviceName
    }

    /// Name reported as `Client=` in the auth header. Jellyfin keys some of its
    /// own per-client behaviour off this string and prints it in playback logs,
    /// so an iPad session must not claim to be the tvOS client.
    public static var defaultClientName: String {
        #if os(tvOS)
            return "Jellyfin-tvOS"
        #elseif os(iOS)
            return "Jellyfin-iOS"
        #else
            return "Jellyfin"
        #endif
    }

    public init(
        server: Server,
        accessToken: String? = nil,
        userId: String? = nil,
        deviceId: String = DeviceProfileBuilder.persistentDeviceId(),
        deviceName: String = JellyfinCredentials.defaultDeviceName,
        clientName: String = JellyfinCredentials.defaultClientName,
        clientVersion: String = JellyfinCredentials.bundleShortVersion()
    ) {
        self.server = server
        self.accessToken = accessToken
        self.userId = userId
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.clientName = clientName
        self.clientVersion = clientVersion
    }

    /// The value for the `Authorization` request header. Jellyfin still
    /// accepts the legacy `MediaBrowser` scheme; sending Client / Device /
    /// DeviceId / Version is mandatory even when no token is present
    /// (needed for `/Users/AuthenticateByName` and Quick Connect).
    public var authorizationHeader: String {
        var parts: [String] = [
            "Client=\"\(clientName)\"",
            "Device=\"\(deviceName)\"",
            "DeviceId=\"\(deviceId)\"",
            "Version=\"\(clientVersion)\"",
        ]
        if let accessToken, !accessToken.isEmpty {
            parts.insert("Token=\"\(accessToken)\"", at: 0)
        }
        return "MediaBrowser " + parts.joined(separator: ", ")
    }

    /// The `User-Agent` value sent on every HTTP request. Format matches
    /// Jellyfin's other clients ("Jellyfin Web/10.9.5", etc.) but uses the
    /// space-separated form the app project settled on:
    /// `jellyfin <platform> <version>`.
    public var userAgent: String {
        #if os(tvOS)
            return "jellyfin tvOS \(clientVersion)"
        #elseif os(iOS)
            return "jellyfin iOS \(clientVersion)"
        #else
            return "jellyfin \(clientVersion)"
        #endif
    }

    /// Reads `CFBundleShortVersionString` from the host app's main bundle
    /// so the version in the UA / Authorization headers tracks whatever
    /// the app was built at — no need to bump a constant in this package
    /// every release. Falls back to "1.0.0" when running under contexts
    /// without a marketing-version Info.plist entry (tests, previews).
    public static func bundleShortVersion() -> String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "1.0.0"
    }
}

/// Thread-safe mutable state box used by the HTTP client. All access is
/// serialised via `OSAllocatedUnfairLock`.
final class JellyfinHTTPState: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Storage>

    struct Storage: Sendable {
        var credentials: JellyfinCredentials
        var onUnauthorized: (@Sendable () -> Void)?
    }

    init(credentials: JellyfinCredentials) {
        lock = OSAllocatedUnfairLock(initialState: Storage(credentials: credentials))
    }

    var credentials: JellyfinCredentials { lock.withLock { $0.credentials } }

    func updateCredentials(_ transform: @Sendable (inout JellyfinCredentials) -> Void) {
        lock.withLock { transform(&$0.credentials) }
    }

    var onUnauthorized: (@Sendable () -> Void)? { lock.withLock { $0.onUnauthorized } }

    func setOnUnauthorized(_ callback: (@Sendable () -> Void)?) {
        lock.withLock { $0.onUnauthorized = callback }
    }

    func fireUnauthorized() {
        // Called outside the lock so the callback may touch this state.
        onUnauthorized?()
    }
}

/// Remembers the most recent `capacity` IDs, forgetting the oldest first.
struct RecentIDs: Sendable {
    let capacity: Int
    private(set) var ids: [UUID] = []

    init(capacity: Int) { self.capacity = capacity }

    /// Returns false when `id` is still remembered.
    mutating func insert(_ id: UUID) -> Bool {
        guard !ids.contains(id) else { return false }
        if ids.count >= capacity { ids.removeFirst() }
        ids.append(id)
        return true
    }
}

/// Alamofire adapter that injects the Jellyfin `Authorization` header, the
/// `X-Emby-Token` shortcut header (still honoured by all supported server
/// versions and cheaper for the server to parse), and standard `Accept` /
/// `Content-Type` defaults.
final class JellyfinRequestInterceptor: RequestInterceptor, @unchecked Sendable {
    private let state: JellyfinHTTPState
    /// Requests whose 401 was already reported. Alamofire consults the retrier
    /// twice for one failure: after validation and after serialization. Those
    /// calls are close together, so only recent requests need remembering.
    private let reported = OSAllocatedUnfairLock(initialState: RecentIDs(capacity: 64))

    init(state: JellyfinHTTPState) { self.state = state }

    func adapt(
        _ urlRequest: URLRequest, for session: Session,
        completion: @escaping (Result<URLRequest, Error>) -> Void
    ) {
        var request = urlRequest
        let creds = state.credentials
        request.setValue(creds.authorizationHeader, forHTTPHeaderField: "Authorization")
        request.setValue(creds.userAgent, forHTTPHeaderField: "User-Agent")
        if let token = creds.accessToken, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        }
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        if request.httpBody != nil, request.value(forHTTPHeaderField: "Content-Type") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        completion(.success(request))
    }

    func retry(
        _ request: Request, for session: Session, dueTo error: Error,
        completion: @escaping (RetryResult) -> Void
    ) {
        // A 401 only means "the session was rejected" when the failed request
        // actually carried a token. An anonymous request answered with 401 says
        // nothing about a stored session and must not sign anyone out. Inspect
        // the sent request, not the current state, which may have changed since.
        if request.response?.statusCode == 401,
            let token = request.request?.value(forHTTPHeaderField: "X-Emby-Token"), !token.isEmpty,
            reported.withLock({ $0.insert(request.id) })
        {
            state.fireUnauthorized()
        }
        completion(.doNotRetry)
    }
}

/// A shared JSONDecoder that handles Jellyfin's PascalCase field names and
/// ISO8601 dates (with and without fractional seconds).
public enum JellyfinJSON {
    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let str = try container.decode(String.self)
            // ISO8601DateFormatter is not Sendable, so build one per call.
            // Jellyfin can send either with or without fractional seconds
            // depending on version/setting.
            let withFrac = ISO8601DateFormatter()
            withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = withFrac.date(from: str) { return d }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let d = plain.date(from: str) { return d }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unrecognised date: \(str)")
        }
        return d
    }

    public static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}
