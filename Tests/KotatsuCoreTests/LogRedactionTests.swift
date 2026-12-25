import Alamofire
import SwiftyBeaver
import XCTest

@testable import KotatsuCore

final class LogRedactionTests: XCTestCase {

    func testRedactedURLMasksSecretsAndKeepsPathAndOtherItems() throws {
        let url = try XCTUnwrap(
            URL(
                string: "https://example.invalid:8096/jf/Videos/1/stream"
                    + "?api_key=s1&ApiKey=s2&Token=s3&access_token=s4&Secret=s5"
                    + "&password=s6&AUTHORIZATION=s7&MediaSourceId=abc&name=a%20b&Static=true"))

        let redacted = AppLogger.redactedURL(url)

        for secret in ["s1", "s2", "s3", "s4", "s5", "s6", "s7"] {
            XCTAssertFalse(redacted.contains("=\(secret)"), "\(secret) leaked: \(redacted)")
        }
        XCTAssertEqual(
            redacted,
            "https://example.invalid:8096/jf/Videos/1/stream"
                + "?api_key=REDACTED&ApiKey=REDACTED&Token=REDACTED&access_token=REDACTED"
                + "&Secret=REDACTED&password=REDACTED&AUTHORIZATION=REDACTED"
                + "&MediaSourceId=abc&name=a%20b&Static=true")
    }

    func testRedactedURLStripsUserInfoAndFragment() throws {
        let url = try XCTUnwrap(URL(string: "https://user:pass@example.invalid/a#token=zzz"))

        XCTAssertEqual(AppLogger.redactedURL(url), "https://example.invalid/a")
    }

    func testRedactedTextMasksHeaderQueryAndJSONForms() {
        let text = """
            Authorization: MediaBrowser Token="hdr-secret", Client="Jellyfin-tvOS"
            GET https://u:pw-secret@example.invalid/socket?ApiKey=query-secret&deviceId=d1
            {"AccessToken":"json-secret","Name":"Alice","Secret" : "qc-secret"}
            {"AccessToken":"truncated-secret
            """

        let redacted = AppLogger.redactedText(text)

        for secret in [
            "hdr-secret", "pw-secret", "query-secret", "json-secret", "qc-secret",
            "truncated-secret",
        ] {
            XCTAssertFalse(redacted.contains(secret), "\(secret) leaked: \(redacted)")
        }
        // An unquoted header value has no reliable end, so the whole line goes.
        XCTAssertTrue(redacted.hasPrefix("Authorization: REDACTED\nGET "))
        XCTAssertTrue(redacted.contains("deviceId=d1"))
        XCTAssertTrue(redacted.contains("\"Name\":\"Alice\""))
    }

    /// Every vector carries `SECRET` and, where the value has spaces, `TAIL`.
    func testRedactedTextMasksWholeCredentialInEveryForm() {
        let vectors = [
            // Authorization schemes, with and without the header name.
            "Authorization: Bearer SECRET",
            "Authorization: Basic SECRET==",
            "authorization=bearer SECRET",
            "Proxy-Authorization: Digest username=\"a\", response=\"SECRET\"",
            "Authorization: MediaBrowser Client=\"a b\", Token=\"SECRET\"",
            "[\"Authorization\": \"Bearer SECRET\", \"Accept\": \"*/*\"]",
            "Authorization = \"MediaBrowser Token=\\\"SECRET\\\", Client=\\\"TAIL\\\"\";",
            "Authorization%3A%20Bearer%20SECRET",
            "request with Bearer SECRET was refused",
            "header=Basic%20SECRET",
            "bearer token: SECRET",
            // Passwords with spaces and punctuation.
            "Pw=\"SECRET with TAIL\"",
            "Pw='SECRET with TAIL'",
            "Pw=SECRET with TAIL",
            "Password=true TAIL",
            "Password=false TAIL",
            "Password=null TAIL",
            "Password=REDACTED TAIL",
            "Password=<redacted> TAIL",
            "{\"Username\":\"a\",\"Pw\":\"SECRET \\\"quoted\\\" TAIL\"}",
            "{\"CurrentPw\":\"SECRET\",\"NewPw\":\"TAIL\"}",
            "Password: SECRET, with; TAIL}",
            "Password=\"SECRET TAIL",
            "?Pw=SECRET%20TAIL",
            "%26pw%3DSECRET%20TAIL",
            "%22Pw%22%3A%22SECRET%20TAIL%22",
            // Tokens.
            "Token=\"SECRET\"",
            "Token=\"SECRET TAIL\"",
            "X-Emby-Token: SECRET",
            "token: Optional(\"SECRET\")",
            "/socket?api_key=SECRET&deviceId=1",
            "GET /?%61pi_key=SECRET",
            "GET /?%61pi_key=SECRET&x=1",
            "GET /?%2561pi_key%3DSECRET",
            "/a?%74oken=SECRET&x=1",
            "/a?ApiKey%3DSECRET%26x%3D1",
            "/a?api%5Fkey%3DSECRET",
            "/a?url=http%253A%252F%252Fh%252Fs%253Fapi_key%253DSECRET",
            "http%3A%2F%2Fuser%3ASECRET%40host%2Fpath",
            // JSON nested inside a JSON string.
            #"{"body":"{\"AccessToken\":\"SECRET TAIL\",\"Name\":\"a\"}"}"#,
            #"{"body":"{\"Pw\":\"SECRET \\\"q\\\" TAIL\",\"Name\":\"a\"}"}"#,
            #"{"body":"{\"Authorization\":\"Bearer SECRET\"}"}"#,
        ]
        for vector in vectors {
            let redacted = AppLogger.redactedText(vector)
            XCTAssertFalse(redacted.contains("SECRET"), "\(vector) → \(redacted)")
            XCTAssertFalse(redacted.contains("TAIL"), "\(vector) → \(redacted)")
            XCTAssertEqual(AppLogger.redactedText(redacted), redacted, "not idempotent")
        }
    }

    /// Foundation prints userInfo, nested errors included, in descriptions.
    func testRedactedTextMasksNestedErrorDescriptions() {
        let inner = NSError(
            domain: "Inner", code: 7,
            userInfo: [
                "headers": ["Authorization": "Bearer SECRET", "X-Emby-Token": "SECRET"],
                "Pw": "SECRET with SECRET",
            ])
        let outer = NSError(
            domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
            userInfo: [
                NSURLErrorFailingURLStringErrorKey: "https://u:SECRET@h/a?api_key=SECRET&x=1",
                NSUnderlyingErrorKey: inner,
            ])
        for text in [
            String(describing: outer), String(reflecting: outer), "\(outer.userInfo)",
            String(describing: inner), "\(inner.userInfo)",
        ] {
            XCTAssertTrue(text.contains("SECRET"), "vector no longer exercises redaction")
            let redacted = AppLogger.redactedText(text)
            XCTAssertFalse(redacted.contains("SECRET"), "\(redacted)")
        }
        XCTAssertEqual(AppLogger.errorKind(outer), "NSURLErrorDomain#-1001")
    }

    func testRedactedTextKeepsDiagnosticsAroundTheSecret() {
        XCTAssertEqual(
            AppLogger.redactedText("open http://h/a?api_key=SECRET&Container=mkv"),
            "open http://h/a?api_key=REDACTED&Container=mkv")
        XCTAssertEqual(
            AppLogger.redactedText(#"{"Pw":"a b","HasPassword":true,"Name":"Alice"}"#),
            #"{"Pw":REDACTED,"HasPassword":REDACTED,"Name":"Alice"}"#)
        XCTAssertEqual(
            AppLogger.redactedText(#"{\"AccessToken\":\"a b\",\"Name\":\"Alice\"}"#),
            #"{\"AccessToken\":REDACTED,\"Name\":\"Alice\"}"#)
        for harmless in [
            "tcpwindow=65535 httpw: 3", "Creating OpenGL ES 2 view failed (0x3000)",
            "authorization failed", "http://h/a?name=a%20b",
        ] {
            XCTAssertEqual(AppLogger.redactedText(harmless), harmless)
        }
    }

    /// A regex that overflows its stack returns the text unmasked.
    func testRedactedTextHandlesLongInput() {
        let filler = String(repeating: #"a\"b token "#, count: 40_000)
        for text in [
            "\"Pw\":\"\(filler)SECRET\"", "Token=\"\(filler)SECRET", "Password: \(filler)SECRET",
            #"\"Token\":\""# + String(repeating: "a b", count: 100_000) + #"SECRET\""#,
        ] {
            XCTAssertFalse(AppLogger.redactedText(text).contains("SECRET"))
        }
    }

    func testRedactedURLMasksURLNestedInAnotherItem() throws {
        let url = try XCTUnwrap(
            URL(
                string: "https://h.invalid/a?next=https%3A%2F%2Fh%2Fb%3Fapi_key%3DSECRET"
                    + "&NewPw=SECRET&x=1"))

        XCTAssertEqual(
            AppLogger.redactedURL(url), "https://h.invalid/a?next=REDACTED&NewPw=REDACTED&x=1")
    }

    func testErrorDescriptionDoesNotExposeBodyOrTransportSecrets() {
        let server = JellyfinAPIError.server(status: 500, body: "free-form body-secret")
        let transport = JellyfinAPIError.transport(underlying: "failed: /a?api_key=url-secret")
        let decoding = JellyfinAPIError.decoding(underlying: "Authorization: Bearer hdr-secret")

        XCTAssertEqual(String(describing: server), "Server error (500)")
        XCTAssertFalse(String(describing: transport).contains("url-secret"))
        XCTAssertFalse(String(describing: decoding).contains("hdr-secret"))
    }

    func testErrorKindNeverEmbedsServerContent() throws {
        struct Payload: Decodable {
            let date: Date
            let map: [String: Int]
        }
        let bodies = [
            #"{"date":"SECRET","map":{}}"#,
            #"{"date":"2026-01-01T00:00:00Z","map":{"SECRET":"SECRET"}}"#,
            #"{"SECRET":1}"#,
            "SECRET",
        ]
        for body in bodies {
            XCTAssertThrowsError(
                try JellyfinJSON.decoder.decode(Payload.self, from: Data(body.utf8))
            ) { error in
                XCTAssertFalse(AppLogger.errorKind(error).contains("SECRET"), "\(body)")
            }
        }
        let url = NSError(
            domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
            userInfo: [NSLocalizedDescriptionKey: "https://h/?api_key=SECRET"])
        XCTAssertEqual(AppLogger.errorKind(url), "NSURLErrorDomain#-1001")
        XCTAssertEqual(
            AppLogger.errorKind(AFError.sessionTaskFailed(error: url)), "NSURLErrorDomain#-1001")
        XCTAssertEqual(
            AppLogger.endpoint(URL(string: "https://u:SECRET@h/jf/Items/1?api_key=SECRET")),
            "/jf/Items/1")
    }

    /// End to end: what reaches the log destinations when the server refuses a
    /// request or answers with something unreadable.
    func testFailedRequestsLogNoBodyHeaderOrQuery() async throws {
        let loopback = try ScriptedHTTPServer { request in
            request.path.hasPrefix("/Broken")
                ? .json(["Unexpected": "BODY-SECRET"])
                : .json(["Message": "BODY-SECRET"], status: 500)
        }
        defer { loopback.stop() }
        let port = try await loopback.start()
        let server = Server(
            id: "s", name: "s", url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)")))
        let client = JellyfinHTTPClient(
            server: server, accessToken: "TOKEN-SECRET", deviceId: "test-device")
        let sink = RecordingDestination()
        AppLogger.log.addDestination(sink)
        defer { AppLogger.log.removeDestination(sink) }

        for path in ["/Refused/1", "/Broken/1"] {
            do {
                _ = try await client.request(
                    .get, path: path, query: ["term": "QUERY-SECRET"], as: UserDTO.self)
                XCTFail("Expected a failure")
            } catch {
                XCTAssertFalse("\(error)".contains("SECRET"))
            }
        }

        let lines = sink.messages.filter { $0.contains("/Refused/1") || $0.contains("UserDTO") }
        XCTAssertTrue(lines.contains("← 500 GET /Refused/1"), "\(lines)")
        XCTAssertTrue(lines.contains("Decoding failed for UserDTO: missing key Id"), "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains("SECRET") }, "\(lines)")
    }
}

/// Keeps warnings and errors, the severities a release log file persists.
private final class RecordingDestination: BaseDestination {
    private let lock = NSLock()
    private var recorded: [String] = []

    override init() {
        super.init()
        minLevel = .warning
        asynchronously = false
    }

    var messages: [String] { lock.withLock { recorded } }

    override func send(
        _ level: SwiftyBeaver.Level, msg: String, thread: String, file: String,
        function: String, line: Int, context: Any?
    ) -> String? {
        lock.withLock { recorded.append(msg) }
        return nil
    }
}
