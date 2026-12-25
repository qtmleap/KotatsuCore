import Alamofire
import Foundation

/// The core HTTP surface. All Jellyfin service implementations go through
/// this one type so we have exactly one place that knows about auth,
/// error mapping, decoding, and cancellation.
public final class JellyfinHTTPClient: @unchecked Sendable {
    private let session: Session
    /// Memory-only on purpose: see `init`.
    let urlCache: URLCache
    let state: JellyfinHTTPState

    public init(
        server: Server,
        accessToken: String? = nil,
        userId: String? = nil,
        deviceId: String = DeviceProfileBuilder.persistentDeviceId(),
        deviceName: String = JellyfinCredentials.defaultDeviceName,
        clientName: String = JellyfinCredentials.defaultClientName,
        clientVersion: String = JellyfinCredentials.bundleShortVersion()
    ) {
        let creds = JellyfinCredentials(
            server: server,
            accessToken: accessToken,
            userId: userId,
            deviceId: deviceId,
            deviceName: deviceName,
            clientName: clientName,
            clientVersion: clientVersion
        )
        let state = JellyfinHTTPState(credentials: creds)
        self.state = state
        let config = URLSessionConfiguration.af.default
        config.timeoutIntervalForRequest = 30
        // Fail fast: waiting for connectivity turns "offline" into an endless
        // spinner instead of an error the UI can offer to retry.
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        // Sized so a full home refresh (shelves + a couple of series detail
        // fetches) fits comfortably. Serves as a safety net for the ~120s
        // Cloudflare read timeout: subsequent same-URL fetches can fall
        // back to the last-good response instead of a decode failure.
        //
        // No disk tier: responses hold one account's library and watch state,
        // and a shared on-disk store would outlive the sign-out and be readable
        // by the next account's client.
        let urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 0)
        self.urlCache = urlCache
        config.urlCache = urlCache
        config.requestCachePolicy = .useProtocolCachePolicy
        // Jellyfin rarely emits Cache-Control on JSON endpoints, so URLSession
        // wouldn't store the response by default. `ResponseCacher.cache`
        // forces every 2xx into `URLCache` regardless of server headers.
        self.session = Session(
            configuration: config,
            interceptor: JellyfinRequestInterceptor(state: state),
            cachedResponseHandler: ResponseCacher.cache
        )
    }

    /// The configuration requests really run with (a copy).
    var sessionConfiguration: URLSessionConfiguration { session.session.configuration }

    // MARK: - Credentials

    public var server: Server { state.credentials.server }
    public var userId: String? { state.credentials.userId }
    public var accessToken: String? { state.credentials.accessToken }
    public var deviceId: String { state.credentials.deviceId }

    /// The `Authorization: MediaBrowser …` header value that would be sent
    /// with the current credentials. Exposed so non-Alamofire callers (e.g.
    /// the image loader that hits `/Users/{id}/Images/Primary` on its own
    /// `URLSession`) can attach the same auth as the API client.
    public var authorizationHeaderValue: String {
        state.credentials.authorizationHeader
    }

    var onUnauthorized: (@Sendable () -> Void)? { state.onUnauthorized }

    public func setOnUnauthorized(_ callback: (@Sendable () -> Void)?) {
        state.setOnUnauthorized(callback)
    }

    public func updateCredentials(accessToken: String?, userId: String?) {
        state.updateCredentials { creds in
            creds.accessToken = accessToken
            creds.userId = userId
        }
    }

    public func updateServer(_ server: Server) {
        state.updateCredentials { $0.server = server }
    }

    /// Drops every cached response. Call when the signed-in account changes.
    public func clearCache() {
        urlCache.removeAllCachedResponses()
    }

    // MARK: - Request

    public func request<T: Decodable & Sendable>(
        _ method: HTTPMethod,
        path: String,
        query: [String: String?] = [:],
        body: (any Encodable & Sendable)? = nil,
        as type: T.Type = T.self,
        decoder: JSONDecoder = JellyfinJSON.decoder
    ) async throws -> T {
        let request = try buildRequest(method: method, path: path, query: query, body: body)
        return try await performDecoding(request, as: type, decoder: decoder)
    }

    /// Void response (2xx accepted, body discarded). Used for POST/DELETE
    /// endpoints like `/Sessions/Playing`, favourites, watched state, etc.
    public func send(
        _ method: HTTPMethod,
        path: String,
        query: [String: String?] = [:],
        body: (any Encodable & Sendable)? = nil
    ) async throws {
        let request = try buildRequest(method: method, path: path, query: query, body: body)
        _ = try await performRaw(request)
    }

    /// Raw request that returns the response body bytes; useful when the
    /// caller wants to decode with a bespoke strategy.
    public func requestData(
        _ method: HTTPMethod,
        path: String,
        query: [String: String?] = [:],
        body: (any Encodable & Sendable)? = nil
    ) async throws -> Data {
        let request = try buildRequest(method: method, path: path, query: query, body: body)
        return try await performRaw(request)
    }

    /// Post an arbitrary JSON dictionary. Used for endpoints like
    /// `/Items/{id}/PlaybackInfo` where the body includes the DeviceProfile,
    /// which is expressed as `[String: Any]` rather than a Codable struct.
    public func requestJSON<T: Decodable & Sendable>(
        _ method: HTTPMethod,
        path: String,
        query: [String: String?] = [:],
        jsonBody: [String: Any],
        as type: T.Type = T.self,
        decoder: JSONDecoder = JellyfinJSON.decoder
    ) async throws -> T {
        let bodyData = try JSONSerialization.data(withJSONObject: jsonBody, options: [])
        var request = try buildRequest(method: method, path: path, query: query, body: nil)
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await performDecoding(request, as: type, decoder: decoder)
    }

    // MARK: - Internals

    private func buildRequest(
        method: HTTPMethod,
        path: String,
        query: [String: String?],
        body: (any Encodable & Sendable)?
    ) throws -> URLRequest {
        let baseURL = state.credentials.server.url
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw JellyfinAPIError.invalidURL
        }
        var basePath = baseURL.path
        if basePath.hasSuffix("/") { basePath.removeLast() }
        let normalisedPath = path.hasPrefix("/") ? path : "/" + path
        components.path = basePath + normalisedPath
        let items = query.compactMap { key, value -> URLQueryItem? in
            guard let value else { return nil }
            return URLQueryItem(name: key, value: value)
        }
        if !items.isEmpty {
            components.queryItems = items
        }
        guard let finalURL = components.url else { throw JellyfinAPIError.invalidURL }
        var request = URLRequest(url: finalURL)
        request.httpMethod = method.rawValue
        if let body {
            request.httpBody = try JellyfinJSON.encoder.encode(AnyEncodable(body))
        }
        return request
    }

    func performRaw(_ urlRequest: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        let method = urlRequest.httpMethod ?? "?"
        let url = urlRequest.url.map(AppLogger.redactedURL) ?? "<no-url>"
        // Warnings and errors persist in release logs: only the path, the
        // status and an error kind go there, never the body.
        let endpoint = AppLogger.endpoint(urlRequest.url)
        AppLogger.debug("→ \(method) \(url)")
        let scope = ServerScope(url: state.credentials.server.url)
        let response = await session.request(urlRequest)
            .redirect(
                using: Redirector(
                    behavior: .modify { _, newRequest, _ in
                        // Never forward the token outside the server's scope.
                        guard let scope, scope.contains(newRequest.url) else { return nil }
                        return newRequest
                    })
            )
            .validate(statusCode: 200..<300)
            // Cancelling the awaiting Task also cancels the underlying request.
            .serializingData(automaticallyCancelling: true)
            .response
        let status = response.response?.statusCode ?? 0
        switch response.result {
        case .success(let data):
            AppLogger.debug("← \(status) \(method) \(url) (\(data.count) bytes)")
            return data
        case .failure(let error):
            if Task.isCancelled || error.isExplicitlyCancelledError { throw CancellationError() }
            if status >= 400 {
                let body = response.data.flatMap { String(data: $0, encoding: .utf8) }
                AppLogger.warning("← \(status) \(method) \(endpoint)")
                throw JellyfinAPIError.fromStatus(status, body: body)
            }
            let reason = AppLogger.errorKind(error)
            AppLogger.error("✕ \(method) \(endpoint) transport=\(reason)")
            throw JellyfinAPIError.transport(underlying: reason)
        }
    }

    func performDecoding<T: Decodable & Sendable>(
        _ urlRequest: URLRequest,
        as type: T.Type,
        decoder: JSONDecoder
    ) async throws -> T {
        let data = try await performRaw(urlRequest)
        if data.isEmpty {
            // Some Jellyfin endpoints return 204 with no body on success.
            if let empty = try? decoder.decode(T.self, from: Data("null".utf8)) {
                return empty
            }
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            let reason = AppLogger.errorKind(error)
            AppLogger.error("Decoding failed for \(String(describing: T.self)): \(reason)")
            throw JellyfinAPIError.decoding(underlying: reason)
        }
    }
}
