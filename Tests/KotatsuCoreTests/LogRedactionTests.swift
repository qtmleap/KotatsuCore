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

    /// Every vector carries `SECRET` and/or `TAIL`. The whole output is pinned,
    /// so neither dropping the text nor eating what surrounds the value passes.
    func testRedactedTextMasksWholeCredentialInEveryForm() {
        let vectors: [(text: String, expected: String)] = [
            // Authorization schemes, with and without the header name.
            ("Authorization: Bearer SECRET", "Authorization: REDACTED"),
            ("Authorization: Basic SECRET==", "Authorization: REDACTED"),
            ("authorization=bearer SECRET", "authorization=REDACTED"),
            (
                "Proxy-Authorization: Digest username=\"a\", response=\"SECRET\"",
                "Proxy-Authorization: REDACTED"
            ),
            (
                "Authorization: MediaBrowser Client=\"a b\", Token=\"SECRET\"",
                "Authorization: REDACTED"
            ),
            (
                "[\"Authorization\": \"Bearer SECRET\", \"Accept\": \"*/*\"]",
                "[\"Authorization\": REDACTED, \"Accept\": \"*/*\"]"
            ),
            (
                "Authorization = \"MediaBrowser Token=\\\"SECRET\\\", Client=\\\"TAIL\\\"\";",
                "Authorization = REDACTED;"
            ),
            ("Authorization%3A%20Bearer%20SECRET", "Authorization%3A%20REDACTED"),
            (
                "request with Bearer SECRET was refused",
                "request with Bearer REDACTED was refused"
            ),
            ("header=Basic%20SECRET", "header=Basic%20REDACTED"),
            // Matches both as a scheme and as a key; masking too much is fine.
            ("bearer token: SECRET", "bearer REDACTED REDACTED"),
            // Passwords with spaces and punctuation.
            ("Pw=\"SECRET with TAIL\"", "Pw=REDACTED"),
            ("Pw='SECRET with TAIL'", "Pw=REDACTED"),
            ("Pw=SECRET with TAIL", "Pw=REDACTED"),
            ("Password=true TAIL", "Password=REDACTED"),
            ("Password=false TAIL", "Password=REDACTED"),
            ("Password=null TAIL", "Password=REDACTED"),
            ("Password=REDACTED TAIL", "Password=REDACTED"),
            ("Password=<redacted> TAIL", "Password=REDACTED"),
            (
                "{\"Username\":\"a\",\"Pw\":\"SECRET \\\"quoted\\\" TAIL\"}",
                "{\"Username\":\"a\",\"Pw\":REDACTED}"
            ),
            (
                "{\"CurrentPw\":\"SECRET\",\"NewPw\":\"TAIL\"}",
                "{\"CurrentPw\":REDACTED,\"NewPw\":REDACTED}"
            ),
            ("Password: SECRET, with; TAIL}", "Password: REDACTED"),
            ("Password=\"SECRET TAIL", "Password=REDACTED"),
            ("?Pw=SECRET%20TAIL", "?Pw=REDACTED"),
            ("%26pw%3DSECRET%20TAIL", "%26pw%3DREDACTED"),
            ("%22Pw%22%3A%22SECRET%20TAIL%22", "%22Pw%22%3AREDACTED"),
            // Tokens.
            ("Token=\"SECRET\"", "Token=REDACTED"),
            ("Token=\"SECRET TAIL\"", "Token=REDACTED"),
            ("X-Emby-Token: SECRET", "X-Emby-Token: REDACTED"),
            ("token: Optional(\"SECRET\")", "token: Optional(REDACTED)"),
            ("/socket?api_key=SECRET&deviceId=1", "/socket?api_key=REDACTED&deviceId=1"),
            ("GET /?%61pi_key=SECRET", "GET /?%61pi_key=REDACTED"),
            ("GET /?%61pi_key=SECRET&x=1", "GET /?%61pi_key=REDACTED&x=1"),
            ("GET /?%2561pi_key%3DSECRET", "GET /?%2561pi_key%3DREDACTED"),
            ("/a?%74oken=SECRET&x=1", "/a?%74oken=REDACTED&x=1"),
            ("/a?ApiKey%3DSECRET%26x%3D1", "/a?ApiKey%3DREDACTED"),
            ("/a?api%5Fkey%3DSECRET", "/a?api%5Fkey%3DREDACTED"),
            (
                "/a?url=http%253A%252F%252Fh%252Fs%253Fapi_key%253DSECRET",
                "/a?url=http%253A%252F%252Fh%252Fs%253Fapi_key%253DREDACTED"
            ),
            ("http%3A%2F%2Fuser%3ASECRET%40host%2Fpath", "http%3A%2F%2FREDACTED%40host%2Fpath"),
            // JSON nested inside a JSON string.
            (
                #"{"body":"{\"AccessToken\":\"SECRET TAIL\",\"Name\":\"a\"}"}"#,
                #"{"body":"{\"AccessToken\":REDACTED,\"Name\":\"a\"}"}"#
            ),
            (
                #"{"body":"{\"Pw\":\"SECRET \\\"q\\\" TAIL\",\"Name\":\"a\"}"}"#,
                #"{"body":"{\"Pw\":REDACTED,\"Name\":\"a\"}"}"#
            ),
            (
                #"{"body":"{\"Authorization\":\"Bearer SECRET\"}"}"#,
                #"{"body":"{\"Authorization\":REDACTED}"}"#
            ),
        ]
        for (text, expected) in vectors {
            XCTAssertTrue(text.contains("SECRET") || text.contains("TAIL"), "no secret in \(text)")
            let redacted = AppLogger.redactedText(text)
            XCTAssertEqual(redacted, expected, text)
            XCTAssertFalse(redacted.contains("SECRET"), "\(text) → \(redacted)")
            XCTAssertFalse(redacted.contains("TAIL"), "\(text) → \(redacted)")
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
        let vectors: [(text: String, expected: String)] = [
            ("\"Pw\":\"\(filler)SECRET\"", "\"Pw\":REDACTED"),
            ("Token=\"\(filler)SECRET", "Token=REDACTED"),
            ("Password: \(filler)SECRET", "Password: REDACTED"),
            (
                #"\"Token\":\""# + String(repeating: "a b", count: 100_000) + #"SECRET\""#,
                #"\"Token\":REDACTED"#
            ),
        ]
        for (text, expected) in vectors {
            let redacted = AppLogger.redactedText("kept before\n\(text)\nkept after")
            // Not XCTAssertEqual: a failure would print hundreds of kilobytes.
            XCTAssertTrue(
                redacted.hasPrefix("kept before\n\(expected)"),
                "\(expected) missing: \(redacted.prefix(80))")
            XCTAssertFalse(redacted.contains("SECRET"), expected)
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
            (#"{"date":"SECRET","map":{}}"#, "corrupted data"),
            (
                #"{"date":"2026-01-01T00:00:00Z","map":{"SECRET":"SECRET"}}"#,
                "type mismatch, expected Int"
            ),
            (#"{"SECRET":1}"#, "missing key date"),
            (#"{"date":null,"map":{"SECRET":1}}"#, "missing value, expected Date"),
            ("SECRET", "corrupted data"),
        ]
        for (body, expectedKind) in bodies {
            XCTAssertThrowsError(
                try JellyfinJSON.decoder.decode(Payload.self, from: Data(body.utf8))
            ) { error in
                XCTAssertEqual(AppLogger.errorKind(error), expectedKind, body)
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

    /// End to end: what reaches the log destinations, at every severity, when
    /// the server refuses a request or answers with something unreadable.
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
                    .get, path: path, query: ["ApiKey": "QUERY-SECRET", "term": "plain-term"],
                    as: UserDTO.self)
                XCTFail("Expected a failure")
            } catch {
                XCTAssertFalse("\(error)".contains("SECRET"))
            }
        }

        // The secrets really travelled, so their absence below means something.
        XCTAssertEqual(loopback.requests.count, 2)
        for request in loopback.requests {
            XCTAssertEqual(request.headers["x-emby-token"], "TOKEN-SECRET")
            XCTAssertTrue(request.path.contains("QUERY-SECRET"), request.path)
        }

        let entries = sink.entries
        assertNoSecrets(in: entries)

        for path in ["/Refused/1", "/Broken/1"] {
            XCTAssertTrue(
                entries.contains {
                    $0.level == .debug && $0.message.hasPrefix("→ GET ")
                        && $0.message.contains(path) && $0.message.contains("ApiKey=REDACTED")
                }, "\(entries)")
        }
        let persisted = entries.filter { $0.level.rawValue >= SwiftyBeaver.Level.warning.rawValue }
        XCTAssertTrue(
            persisted.contains { $0.level == .warning && $0.message == "← 500 GET /Refused/1" },
            "\(persisted)")
        XCTAssertTrue(
            persisted.contains {
                $0.level == .error && $0.message == "Decoding failed for UserDTO: missing key Id"
            }, "\(persisted)")
        // Debug lines keep harmless query items; persisted severities keep none.
        XCTAssertFalse(persisted.contains { $0.message.contains("plain-term") }, "\(persisted)")
    }

    /// End to end over a real WebSocket: the token is in the socket URL and the
    /// frames carry credentials, through every branch that logs about them.
    func testSyncPlaySocketLogsNoTokenOrFrameSecret() async throws {
        let wire = try SyncPlayWireServer()
        defer { wire.stop() }
        let port = try await wire.start()
        let server = Server(
            id: "s", name: "s", url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)")))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let service = JellyfinSyncPlayService(
            http: JellyfinHTTPClient(
                server: server, accessToken: "TOKEN-SECRET", deviceId: "test-device"),
            urlSession: session)
        let sink = RecordingDestination()
        AppLogger.log.addDestination(sink)
        defer { AppLogger.log.removeDestination(sink) }

        _ = try await service.availableGroups()
        try await wire.waitForSocket()

        let ignored = SyncPlayWireFrames.other(
            messageType: "Sessions",
            data: [
                "AccessToken": "FRAME-SECRET", "Client": "plain-client",
                "Url": "/socket?ApiKey=TOKEN-SECRET&x=1",
            ])
        try await wire.sendText(ignored)
        try await wire.sendBinary(Data(ignored.utf8))
        try await wire.sendText("Authorization: Bearer FRAME-SECRET")
        try await wire.sendText(
            SyncPlayWireFrames.json([
                "MessageType": "SyncPlayCommand", "Data": ["Command": ["Secret": "FRAME-SECRET"]],
            ]))
        // Frames are handled in order, so this one proves the others were.
        try await wire.sendText(SyncPlayWireFrames.command("Stop"))
        try await sink.wait(for: "SyncPlay WS SendCommand: Stop")
        // The resulting error's userInfo holds the socket URL, token included.
        wire.stop()
        try await sink.wait(for: "SyncPlay WS: receive ended — ")

        let entries = sink.entries
        assertNoSecrets(in: entries)

        let rawIgnored =
            #"SyncPlay WS raw ← {"Data":{"AccessToken":REDACTED,"Client":"plain-client","#
            + #""Url":"\/socket?ApiKey=REDACTED&x=1"},"MessageId":"m-3","MessageType":"Sessions"}"#
        XCTAssertEqual(
            entries.filter { $0.level == .debug && $0.message == rawIgnored }.count, 2,
            "expected the text and the binary frame: \(entries)")
        let expected: [(SwiftyBeaver.Level, String)] = [
            (.info, "SyncPlay WS: connecting"),
            (.debug, "SyncPlay WS raw ← Authorization: REDACTED"),
            (.warning, "SyncPlay WS: decode ignored — DecodingError"),
            (.warning, "SyncPlay WS: command decode failed — DecodingError"),
        ]
        for (level, message) in expected {
            XCTAssertTrue(
                entries.contains { $0.level == level && $0.message == message },
                "missing \(message): \(entries)")
        }
    }

    /// Scans every captured line: filtering first could hide the leaking one.
    private func assertNoSecrets(
        in entries: [RecordingDestination.Entry], file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(entries.isEmpty, "nothing was captured", file: file, line: line)
        for entry in entries {
            for secret in ["TOKEN-SECRET", "BODY-SECRET", "QUERY-SECRET", "FRAME-SECRET"] {
                XCTAssertFalse(
                    entry.message.contains(secret), "\(secret) leaked: \(entry)",
                    file: file, line: line)
            }
        }
    }
}

/// Keeps every line of every severity, unformatted.
private final class RecordingDestination: BaseDestination, @unchecked Sendable {
    struct Entry {
        let level: SwiftyBeaver.Level
        let message: String
    }

    private let lock = NSLock()
    private var recorded: [Entry] = []

    override init() {
        super.init()
        minLevel = .verbose
        asynchronously = false
    }

    var entries: [Entry] { lock.withLock { recorded } }

    /// Bounded wait for a line starting with `prefix`.
    func wait(for prefix: String, timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if entries.contains(where: { $0.message.hasPrefix(prefix) }) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SyncPlayWireServer.WireError.timeout("log line \(prefix)")
    }

    override func send(
        _ level: SwiftyBeaver.Level, msg: String, thread: String, file: String,
        function: String, line: Int, context: Any?
    ) -> String? {
        lock.withLock { recorded.append(Entry(level: level, message: msg)) }
        return nil
    }
}
