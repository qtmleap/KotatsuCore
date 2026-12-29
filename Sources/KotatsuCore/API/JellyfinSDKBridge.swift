import Alamofire
import Foundation
import JellyfinSDK
import os

// Where Kotatsu's account requests meet `JellyfinSDK`. Both modules have types
// named `JellyfinAPIError`, `QuickConnectSession` and `JellyfinAuthService`;
// unqualified names are Kotatsu's.

/// Introduces the app to the server exactly as `JellyfinHTTPClient` does, so that
/// a sign-in and the playback after it belong to the same device.
struct KotatsuDeviceMetadata: JellyfinDeviceMetadataProvider {
    let deviceId: String
    var clientName: String { JellyfinCredentials.defaultClientName }
    var clientVersion: String { JellyfinCredentials.bundleShortVersion() }
    var deviceName: String { JellyfinCredentials.defaultDeviceName }
}

// Requests about accounts that the SDK does not offer, or whose response it
// reduces. Send them with `JellyfinClient.isolated`.

struct PublicSystemInfoRequest: JellyfinRequestType {
    typealias ResponseType = SystemInfoPublicDTO
    let method = HTTPMethod.get
    let path = "/System/Info/Public"
    let requiresAuth = false
}

struct PublicUsersRequest: JellyfinRequestType {
    typealias ResponseType = [UserDTO]
    let method = HTTPMethod.get
    let path = "/Users/Public"
    let requiresAuth = false
}

struct AccountProfileRequest: JellyfinRequestType {
    typealias ResponseType = UserDTO
    let method = HTTPMethod.get
    let path: String
    init(userId: String) throws { path = try JellyfinPath.build("Users", userId) }
}

struct AccountLogoutRequest: JellyfinRequestType {
    let method = HTTPMethod.post
    let path = "/Sessions/Logout"
}

extension JellyfinClient {
    /// 8 seconds per request; no cookies, cache or stored credentials, so it can
    /// be shared by requests of different accounts.
    static let isolatedTransport = AlamofireJellyfinTransport(
        configuration: AlamofireJellyfinTransport.isolatedConfiguration())

    /// A client fixed to one server and token. It never touches the active
    /// `JellyfinHTTPClient`, so a slow response can neither observe nor change the
    /// session, and it refuses redirects out of the server's scope.
    static func isolated(
        server: Server, accessToken: String? = nil, deviceId: String
    ) -> JellyfinClient {
        JellyfinClient(
            metadata: KotatsuDeviceMetadata(deviceId: deviceId), serverURL: server.url,
            accessToken: accessToken, transport: isolatedTransport)
    }
}

/// Keeps the body of the last response. The SDK's session omits the user's
/// policy, which Kotatsu needs for `UserProfile.hasParentalControls`.
final class ResponseRecorder: JellyfinTransport {
    private let base: any JellyfinTransport
    private let last = OSAllocatedUnfairLock(initialState: Data())

    init(base: any JellyfinTransport = JellyfinClient.isolatedTransport) { self.base = base }

    var body: Data { last.withLock { $0 } }

    func data(
        for request: URLRequest, authorizer: JellyfinAuthInterceptor,
        scope: JellyfinSDK.ServerScope
    ) async throws -> (Data, HTTPURLResponse) {
        let answer = try await base.data(for: request, authorizer: authorizer, scope: scope)
        last.withLock { $0 = answer.0 }
        return answer
    }
}

// MARK: - Errors

extension JellyfinAPIError {
    /// Runs SDK calls, translating their errors to the ones Kotatsu's callers know.
    static func translating<T>(
        isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T
    ) async throws -> T {
        do {
            return try await body()
        } catch JellyfinSDK.JellyfinAPIError.cancelled {
            throw CancellationError()
        } catch let error as JellyfinSDK.JellyfinAPIError {
            throw JellyfinAPIError(error)
        } catch is JellyfinRequestError {
            throw JellyfinAPIError.invalidURL
        }
    }

    init(_ error: JellyfinSDK.JellyfinAPIError) {
        switch error {
        case .invalidServerURL: self = .invalidURL
        case .unauthorized, .quickConnectDisabled: self = .unauthorized
        case .forbidden: self = .forbidden
        case .notFound, .quickConnectExpired: self = .notFound
        case .rateLimited: self = .rateLimited
        case .httpError(let status):
            // A refused redirect is not a transport failure: retrying gets the same one.
            self = .server(
                status: status,
                body: (300..<400).contains(status)
                    ? "Redirected outside the server address; enter the canonical URL" : nil)
        case .serviceUnavailable: self = .server(status: 503, body: nil)
        case .endpointObsolete: self = .server(status: 410, body: nil)
        case .decodingError(let kind): self = .decoding(underlying: kind)
        // No `default`: a status the SDK starts to name must not become a transport failure.
        case .networkUnavailable, .timeout, .sslError, .untrustedCertificate,
            .insecureConnectionBlocked, .localNetworkDenied, .transportError, .cancelled:
            self = .transport(underlying: Self.transportCode(of: error))
        }
    }

    /// Connection failures that another address, least of all a plain `http` one,
    /// must not or cannot get around: a refused certificate may mean an interception,
    /// and ATS and local network refusals are not the server's doing. Takes whatever
    /// an `AuthService` throws.
    static func forbidsAnotherAddress(_ error: any Error) -> Bool {
        let failure: JellyfinSDK.JellyfinAPIError? =
            switch error {
            case let error as JellyfinSDK.JellyfinAPIError: error
            case let error as JellyfinAPIError: JellyfinSDK.JellyfinAPIError(error)
            case let error as URLError:
                JellyfinSDK.JellyfinAPIError(
                    .transport(underlying: urlErrorCode(error.code)))
            default: nil
            }
        switch failure {
        case .untrustedCertificate, .insecureConnectionBlocked, .localNetworkDenied: return true
        default: return false
        }
    }

    /// Stands in for a `domain#code`: the system reports this denial with codes that
    /// otherwise mean "offline" or "cannot connect".
    fileprivate static let localNetworkDeniedCode = "localNetworkDenied"

    /// The `domain#code` form that callers already tell offline and timeout by.
    private static func transportCode(of error: JellyfinSDK.JellyfinAPIError) -> String {
        switch error {
        case .networkUnavailable: urlErrorCode(.notConnectedToInternet)
        case .timeout: urlErrorCode(.timedOut)
        case .sslError: urlErrorCode(.secureConnectionFailed)
        case .untrustedCertificate: urlErrorCode(.serverCertificateUntrusted)
        case .insecureConnectionBlocked:
            urlErrorCode(.appTransportSecurityRequiresSecureConnection)
        case .localNetworkDenied: localNetworkDeniedCode
        case .transportError(let code): code
        default: JellyfinLogRedactor.errorKind(error)
        }
    }

    private static func urlErrorCode(_ code: URLError.Code) -> String {
        "\(NSURLErrorDomain)#\(code.rawValue)"
    }
}

extension JellyfinSDK.JellyfinAPIError {
    init(_ error: JellyfinAPIError) {
        switch error {
        case .invalidURL: self = .invalidServerURL
        case .unauthorized: self = .unauthorized
        case .forbidden: self = .forbidden
        case .notFound: self = .notFound
        case .rateLimited: self = .rateLimited(retryAfter: nil)
        case .server(status: 410, _): self = .endpointObsolete
        case .server(status: 503, _): self = .serviceUnavailable(retryAfter: nil)
        case .server(let status, _): self = .httpError(statusCode: status)
        case .transport(let underlying): self = Self.connectionFailure(underlying)
        case .decoding(let underlying): self = .decodingError(kind: underlying)
        case .invalidResponse: self = .decodingError(kind: "invalid response")
        case .missingField(let name): self = .decodingError(kind: "missing \(name)")
        }
    }

    private static func connectionFailure(_ underlying: String) -> Self {
        if underlying == JellyfinAPIError.localNetworkDeniedCode { return .localNetworkDenied }
        let prefix = "\(NSURLErrorDomain)#"
        guard underlying.hasPrefix(prefix), let code = Int(underlying.dropFirst(prefix.count))
        else { return .transportError(code: underlying) }
        switch URLError.Code(rawValue: code) {
        case .notConnectedToInternet: return .networkUnavailable
        case .timedOut: return .timeout
        case .secureConnectionFailed: return .sslError
        case .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
            .clientCertificateRejected, .clientCertificateRequired:
            return .untrustedCertificate
        case .appTransportSecurityRequiresSecureConnection: return .insecureConnectionBlocked
        default: return .transportError(code: underlying)
        }
    }
}
