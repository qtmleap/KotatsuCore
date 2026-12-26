import Foundation
import JellyfinSDK

// MARK: - JFRequest send

extension JellyfinHTTPClient {
    /// Execute a `JFRequest` and decode the response into `R.Response`.
    /// For endpoints that return no body, use `Response = JFEmptyResponse` and
    /// the response is discarded.
    public func send<R: JFRequest>(
        _ request: R, decoder: JSONDecoder = JellyfinJSON.decoder
    )
        async throws -> R.Response
    {
        let urlRequest = try makeURLRequest(for: request)
        if R.Response.self == JFEmptyResponse.self,
            let empty = JFEmptyResponse() as? R.Response
        {
            _ = try await performRaw(urlRequest)
            return empty
        }
        return try await performDecoding(urlRequest, as: R.Response.self, decoder: decoder)
    }

    /// Build the `URLRequest` for a JFRequest without sending it. Exposed for
    /// tests that want to verify path/method/body encoding end-to-end.
    public func makeURLRequest<R: JFRequest>(for request: R) throws -> URLRequest {
        let url = try request.buildURL(baseURL: state.credentials.server.url)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.cachePolicy = request.cachePolicy
        if let body = try request.bodyData() {
            urlRequest.httpBody = body
            if urlRequest.value(forHTTPHeaderField: "Content-Type") == nil {
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        return urlRequest
    }
}

// MARK: - Unauthenticated

extension JellyfinHTTPClient {
    /// One-off request against an arbitrary URL that doesn't need auth (used
    /// for `/System/Info/Public` during server discovery). Like
    /// `JellyfinAuthService.discoverServer(url:)` it sends no cookies, gives up
    /// after 8 seconds and refuses a redirect out of the
    /// server's scope. Cancelling the awaiting task cancels the request and throws
    /// `CancellationError`.
    public static func discover(url: URL) async throws -> SystemInfoPublicDTO {
        try Task.checkCancellation()
        let client = JellyfinClient.isolated(
            server: Server(id: "", name: "", url: url),
            deviceId: DeviceProfileBuilder.persistentDeviceId())
        return try await JellyfinAPIError.translating {
            try await client.send(PublicSystemInfoRequest())
        }
    }
}

/// Type-erased Encodable used so we can accept any Encodable body without
/// making every service generic on its request type.
struct AnyEncodable: Encodable {
    let base: any Encodable
    init(_ base: any Encodable) { self.base = base }
    func encode(to encoder: Encoder) throws { try base.encode(to: encoder) }
}
