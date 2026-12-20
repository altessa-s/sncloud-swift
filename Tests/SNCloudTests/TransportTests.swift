// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization
import Testing

@testable import SNCloud

// The production transport and its delegates, with a server under them.
//
// Everything else reaches the protocol through `ScriptedTransport`, which is the
// right seam for the protocol and the wrong one for this file: a double answers
// from a fixture and steps over every line that exists because the answer came
// off a socket — the ceiling that stops a body mid-flight, the progress
// reported as bytes arrive, the redirect the loading system follows on its own,
// the file a delegate has to claim before it returns. These run
// `SNURLSessionTransport`, `DownloadRouter`, `UploadSender` and
// `RedirectWatcher` themselves, over a `URLProtocol` answering from a script.
// No network.

// MARK: - Small requests

/// Pins that a reply body one byte over the transport's size limit fails with an oversized-response error.
@Test("A body past the ceiling is refused rather than carried upwards")
func refusesABodyPastTheCeiling() async throws {
    let over = SNURLSessionTransport.bodyLimit + 1
    let url = ScriptedServer.expect(.init(chunks: [Data(count: over)]))
    let session = ScriptedServer.session()

    defer { session.finishTasksAndInvalidate() }

    await #expect(throws: SNError.oversizedResponse(bytes: over, limit: SNURLSessionTransport.bodyLimit)) {
        _ = try await SNURLSessionTransport(session: session).send(URLRequest(url: url))
    }
}

/// Pins that a reply that is not an HTTP response fails with a malformed-response error.
@Test("A reply that is not HTTP is refused rather than cast away")
func refusesAReplyThatIsNotHTTP() async throws {
    let url = ScriptedServer.expect(.init(isHTTP: false, chunks: [Data("a reply".utf8)]))
    let session = ScriptedServer.session()

    defer { session.finishTasksAndInvalidate() }

    await #expect(throws: SNError.malformedResponse("response is not HTTP")) {
        _ = try await SNURLSessionTransport(session: session).send(URLRequest(url: url))
    }
}

/// Pins that a GET redirected to another origin arrives without the token, channel and cookie headers.
@Test("A cross-origin redirect of a GET loses the account's credentials on the way")
func stripsCredentialsOnARedirect() async throws {
    let target = ScriptedServer.expect(.init(chunks: [Data("ok".utf8)]), host: "storage.invalid")
    let start = ScriptedServer.expect(.init(redirectsTo: target), host: "viewer.invalid")
    let session = ScriptedServer.session(delegate: RedirectWatcher())

    defer { session.finishTasksAndInvalidate() }

    var request = URLRequest(url: start)
    request.setValue("token", forHTTPHeaderField: "x-access-token")
    request.setValue("token_MACOSuuid_1", forHTTPHeaderField: "channel")
    request.setValue("XSRF-TOKEN=x", forHTTPHeaderField: "Cookie")

    let (data, _) = try await SNURLSessionTransport(session: session).send(request)

    #expect(data == Data("ok".utf8))
    let arrived = ScriptedServer.headers(target)
    #expect(arrived["x-access-token"] == nil)
    #expect(arrived["channel"] == nil)
    #expect(arrived["Cookie"] == nil)
}

/// Pins that a POST redirected to another origin is not followed: the 302 comes back and the target is never reached.
@Test("A cross-origin redirect of a POST is not followed at all")
func refusesToCarryABodyAcrossOrigins() async throws {
    let target = ScriptedServer.expect(.init(chunks: [Data("ok".utf8)]), host: "elsewhere.invalid")
    let start = ScriptedServer.expect(.init(redirectsTo: target), host: "viewer.invalid")
    let session = ScriptedServer.session(delegate: RedirectWatcher())

    defer { session.finishTasksAndInvalidate() }

    var request = URLRequest(url: start)
    request.httpMethod = "POST"
    request.httpBody = Data(#"{"password":"digest"}"#.utf8)

    let (_, response) = try await SNURLSessionTransport(session: session).send(request)

    #expect(response.statusCode == 302, "the redirect's own answer comes back")
    #expect(!ScriptedServer.reached(target), "the body was carried to another origin")
}

// MARK: - Downloads

/// Tests of the download router against the scripted server.
@Suite("A download, over the delegate that carries it", .serialized)
struct DownloadDelegateTests {
    /// Size of one scripted body piece.
    static let chunk = 64 << 10
    /// Body pieces the scripted server sends for a download.
    static let chunks = Array(repeating: Data(count: chunk), count: 8)
    /// Total length of `chunks` in bytes.
    static let bodyLength = Int64(chunk * 8)

    /// Pins that a download reports progress in several steps ending at the full length and returns a readable file.
    @Test("A download reports while it arrives and hands over a file that lives")
    func reportsAndHandsOverAFile() async throws {
        let url = ScriptedServer.expect(.init(chunks: Self.chunks))
        let router = DownloadRouter()
        let session = ScriptedServer.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let reports = Mutex<[Int64]>([])

        let (file, response) = try await router.run(
            URLRequest(url: url),
            ceiling: DownloadCeiling(limitBytes: .max),
            onProgress: { done, _ in reports.withLock { $0.append(done) } },
            in: session
        )

        defer { try? FileManager.default.removeItem(at: file) }

        #expect(response.statusCode == 200)
        #expect(try Data(contentsOf: file).count == Int(Self.bodyLength))
        #expect(reports.withLock { $0.count } > 1, "progress came in one lump at the end")
        #expect(reports.withLock { $0.last } == Self.bodyLength)
    }

    /// Pins that a declared length over the ceiling fails with an oversized-response error.
    @Test("A declared length past the ceiling is refused before the body")
    func refusesADeclaredLength() async {
        let url = ScriptedServer.expect(.init(chunks: Self.chunks))
        let router = DownloadRouter()
        let session = ScriptedServer.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        await #expect(throws: SNError.oversizedResponse(bytes: Int(Self.bodyLength), limit: 1024)) {
            _ = try await router.run(
                URLRequest(url: url), ceiling: DownloadCeiling(limitBytes: 1024), onProgress: { _, _ in }, in: session
            )
        }
    }

    /// Pins that a body with no declared length is stopped once it passes the ceiling, and the server sees the stop.
    @Test("A body running past the ceiling without declaring it is stopped")
    func stopsAnUndeclaredOverrun() async {
        let url = ScriptedServer.expect(.init(declaresLength: false, chunks: Self.chunks, stallsUntilStopped: 2))
        let router = DownloadRouter()
        let session = ScriptedServer.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        await #expect(throws: SNError.self) {
            _ = try await router.run(
                URLRequest(url: url),
                ceiling: DownloadCeiling(limitBytes: Int64(Self.chunk) + 1),
                onProgress: { _, _ in },
                in: session
            )
        }
        #expect(await ScriptedServer.stops(url), "the refusal did not reach the wire")
        #expect(ScriptedServer.delivered(url) < Self.chunks.count)
    }

    /// Pins that cancelling the awaiting task takes the request off the wire.
    @Test("A download the caller gave up on is taken off the wire")
    func cancelsOnTheWire() async {
        let url = ScriptedServer.expect(.init(parks: true))
        let router = DownloadRouter()
        let session = ScriptedServer.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let asking = Task {
            try await router.run(
                URLRequest(url: url), ceiling: DownloadCeiling(limitBytes: .max), onProgress: { _, _ in }, in: session)
        }
        await until("the request to reach the wire") { ScriptedServer.reached(url) }
        asking.cancel()
        #expect(await ScriptedServer.stops(url))
    }
}

/// Pins the ceiling rule: it refuses when the written or the declared size is over the limit and ignores a declared -1.
@Test("The ceiling believes whichever of the two numbers is larger, and an undeclared length says nothing")
func ceilingRule() {
    let ceiling = DownloadCeiling(limitBytes: 100)
    #expect(ceiling.refusal(written: 50, expected: -1) == nil)
    #expect(ceiling.refusal(written: 100, expected: 100) == nil)
    #expect(ceiling.refusal(written: 10, expected: 101) == .oversizedResponse(bytes: 101, limit: 100))
    #expect(ceiling.refusal(written: 101, expected: 10) == .oversizedResponse(bytes: 101, limit: 100))
}

// MARK: - Uploads

/// Pins that an upload from a file reports the 200 answer and body and reaches the server.
@Test("A file goes up from disk, its progress reported, its answer read")
func uploadsFromDisk() async throws {
    let url = ScriptedServer.expect(.init(chunks: [Data(#"{"success":true}"#.utf8)]))
    let session = ScriptedServer.session()

    defer { session.finishTasksAndInvalidate() }

    let file = try ScratchFile.write(Data(count: 200_000))

    defer { try? FileManager.default.removeItem(at: file) }

    var request = URLRequest(url: url)
    request.httpMethod = "PUT"

    let (data, response) = try await SNURLSessionTransport(session: session).upload(request, fromFile: file) { _, _ in }

    #expect(response.statusCode == 200)
    #expect(String(decoding: data, as: UTF8.self) == #"{"success":true}"#)
    #expect(ScriptedServer.reached(url))
}

// MARK: - Waiting

/// Poll until `condition` holds, and fail the test — rather than hang the run —
/// if it does not within `seconds`.
func until(_ what: String, within seconds: TimeInterval = 10, _ condition: @Sendable () async -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))

    while ContinuousClock.now < deadline {
        if await condition() { return }

        try? await Task.sleep(for: .milliseconds(2))
    }

    Issue.record("timed out waiting for \(what)")
}

// MARK: - The server

/// A server answering from a script written before the request goes out: a
/// status, a body in as many pieces as the test wants, a length declared or
/// not, a redirect, a reply that is not HTTP. A copy of `rmcloud-swift`'s.
final class ScriptedServer: URLProtocol {
    /// What the server does for one URL: the response, how the body is delivered and when it stalls or never answers.
    struct Script: Sendable {
        /// HTTP status of the reply.
        var status = 200
        /// Whether the reply is an HTTP response at all.
        var isHTTP = true
        /// If set, the reply is a 302 to this URL.
        var redirectsTo: URL?
        /// Whether the response declares a Content-Length.
        var declaresLength = true
        /// Pieces the body is delivered in.
        var chunks: [Data] = []
        /// Never answer: the only way out is the caller giving up.
        var parks = false
        /// The pause between pieces, so a delegate's decision can arrive in time.
        var pace: TimeInterval = 0.005
        /// After this many pieces, wait for the stop instead of pacing on.
        var stallsUntilStopped: Int?
    }

    /// A scripted URL's script together with what the server saw happen to it.
    private struct Exchange {
        /// The script to follow.
        var script: Script
        /// Whether the request has arrived.
        var reached = false
        /// Number of body pieces delivered.
        var delivered = 0
        /// Whether the client has stopped loading.
        var stopped = false
        /// Headers the request arrived with.
        var headers: [String: String] = [:]
    }

    /// Exchanges by absolute URL.
    private static let exchanges = Mutex<[String: Exchange]>([:])

    /// Registers a script under a new unique URL on `host` and returns that URL.
    static func expect(_ script: Script, host: String = "server.invalid") -> URL {
        let url = URL.constant("https://\(host)/api/\(UUID().uuidString)")
        exchanges.withLock { $0[url.absoluteString] = Exchange(script: script) }
        return url
    }

    /// Returns whether a request for `url` has reached the server.
    static func reached(_ url: URL) -> Bool {
        exchanges.withLock { $0[url.absoluteString]?.reached ?? false }
    }

    /// Returns the headers the request for `url` arrived with.
    static func headers(_ url: URL) -> [String: String] {
        exchanges.withLock { $0[url.absoluteString]?.headers ?? [:] }
    }

    /// Returns how many body pieces were delivered for `url`.
    static func delivered(_ url: URL) -> Int {
        exchanges.withLock { $0[url.absoluteString]?.delivered ?? 0 }
    }

    /// Waits for the request for `url` to be stopped by the client and returns whether it was.
    static func stops(_ url: URL) async -> Bool {
        await until("the request to be called off") {
            exchanges.withLock { $0[url.absoluteString]?.stopped ?? false }
        }
        return exchanges.withLock { $0[url.absoluteString]?.stopped ?? false }
    }

    /// A session that goes nowhere but here.
    static func session(delegate: (any URLSessionDelegate)? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedServer.self]
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    /// Accepts every request.
    override static func canInit(with request: URLRequest) -> Bool { true }
    /// Returns the request unchanged.
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// Records the arrival, then answers with a redirect, nothing at all, or the scripted response and body pieces.
    override func startLoading() {
        let arrived = request.allHTTPHeaderFields ?? [:]

        guard let url = request.url,
            let script = Self.exchanges.withLock({ held -> Script? in
                guard var exchange = held[url.absoluteString] else { return nil }

                exchange.reached = true
                exchange.headers = arrived
                held[url.absoluteString] = exchange
                return exchange.script
            })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        guard !script.parks else { return }

        if let target = script.redirectsTo {
            let response = HTTPURLResponse.fake(302, for: url, headers: ["Location": target.absoluteString])
            var following = URLRequest(url: target)
            following.httpMethod = request.httpMethod
            following.allHTTPHeaderFields = request.allHTTPHeaderFields
            following.httpBody = request.httpBody
            client?.urlProtocol(self, wasRedirectedTo: following, redirectResponse: response)
            // The 302 is a response in its own right: a delegate that declines
            // the hop is handed it as the answer, as from a real server, and a
            // load that finished without one traps in the loading system.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        // Written from elsewhere: `stopLoading` arrives on this thread, and a
        // body handed over in one stretch could never be interrupted.
        nonisolated(unsafe) let me = self
        let client = self.client
        let key = url.absoluteString
        DispatchQueue.global().async {
            let length = script.chunks.reduce(0) { $0 + $1.count }
            let response: URLResponse =
                script.isHTTP
                ? HTTPURLResponse.fake(
                    script.status, for: url, headers: script.declaresLength ? ["Content-Length": String(length)] : [:]
                )
                : URLResponse(
                    url: url, mimeType: "application/octet-stream",
                    expectedContentLength: script.declaresLength ? length : -1, textEncodingName: nil
                )
            client?.urlProtocol(me, didReceive: response, cacheStoragePolicy: .notAllowed)

            for (index, chunk) in script.chunks.enumerated() {
                if index == script.stallsUntilStopped {
                    var patience = 1000

                    while patience > 0, Self.exchanges.withLock({ $0[key]?.stopped == false }) {
                        Thread.sleep(forTimeInterval: 0.005)
                        patience -= 1
                    }
                }

                guard Self.exchanges.withLock({ $0[key]?.stopped == false }) else { return }

                client?.urlProtocol(me, didLoad: chunk)
                Self.exchanges.withLock { $0[key]?.delivered += 1 }
                Thread.sleep(forTimeInterval: script.pace)
            }

            client?.urlProtocolDidFinishLoading(me)
        }
    }

    /// Records that the client stopped loading, which ends delivery.
    override func stopLoading() {
        guard let key = request.url?.absoluteString else { return }

        Self.exchanges.withLock { $0[key]?.stopped = true }
    }
}

/// Pins that a JSON or upload reply with no declared length is stopped once past the body limit, and the server
/// sees the stop.
@Test("JSON and upload replies are stopped mid-body without a declared length", arguments: [false, true])
func streamingBodyLimit(_ upload: Bool) async throws {
    let chunk = Data(count: 1024 * 1024)
    let url = ScriptedServer.expect(
        .init(
            declaresLength: false, chunks: Array(repeating: chunk, count: 40), stallsUntilStopped: 33
        ))
    let session = ScriptedServer.session()

    defer { session.finishTasksAndInvalidate() }

    let transport = SNURLSessionTransport(session: session)
    let file = try ScratchFile.write(Data("synthetic".utf8))

    defer { try? FileManager.default.removeItem(at: file) }

    var request = URLRequest(url: url)
    request.httpMethod = upload ? "PUT" : "GET"
    await #expect(throws: SNError.oversizedResponse(bytes: 33 * 1024 * 1024, limit: SNURLSessionTransport.bodyLimit)) {
        if upload {
            _ = try await transport.upload(request, fromFile: file) { _, _ in }
        } else {
            _ = try await transport.send(request)
        }
    }
    #expect(await ScriptedServer.stops(url))
    #expect(ScriptedServer.delivered(url) == 33)
}

/// Pins that cancelling a JSON request or upload the server never answers fails it with a cancelled error and
/// stops the request.
@Test("Cancelling a JSON request or upload reply wakes its reader", arguments: [false, true])
func responseCancellation(_ upload: Bool) async throws {
    let url = ScriptedServer.expect(.init(parks: true))
    let session = ScriptedServer.session()

    defer { session.finishTasksAndInvalidate() }

    let file = try ScratchFile.write(Data("synthetic".utf8))

    defer { try? FileManager.default.removeItem(at: file) }

    let reading = Task {
        let transport = SNURLSessionTransport(session: session)
        var request = URLRequest(url: url)
        request.httpMethod = upload ? "PUT" : "GET"

        if upload {
            return try await transport.upload(request, fromFile: file) { _, _ in }
        }

        return try await transport.send(request)
    }
    await until("the response request to arrive") { ScriptedServer.reached(url) }
    reading.cancel()

    do {
        _ = try await reading.value
        Issue.record("the cancelled response reader succeeded")
    } catch {
        #expect((error as? URLError)?.code == .cancelled)
    }

    #expect(await ScriptedServer.stops(url))
}

/// Pins that the default download refuses a body over the byte limit and writes a file for a body within it.
@Test("The default transport download checks its byte limit before creating a file")
func defaultDownloadLimit() async throws {
    /// Transport that answers every request with the same three bytes.
    struct MemoryTransport: SNTransporting {
        /// Returns the three bytes with a fake 200 response.
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (Data([1, 2, 3]), .fake(for: request.url))
        }
    }

    let request = URLRequest(url: .constant("https://storage.invalid/file"))
    await #expect(throws: SNError.oversizedResponse(bytes: 3, limit: 2)) {
        let (file, _) = try await MemoryTransport().download(request, limitBytes: 2) { _, _ in }
        try FileManager.default.removeItem(at: file)
    }
    let (file, _) = try await MemoryTransport().download(request, limitBytes: 3) { _, _ in }

    defer { try? FileManager.default.removeItem(at: file) }

    #expect(try Data(contentsOf: file) == Data([1, 2, 3]))
}

/// Pins that a download whose task was cancelled before it began fails as cancelled with no delegate callback.
@Test("A download cancelled before registration needs no delegate callback")
func preCancelledDownload() async throws {
    let router = DownloadRouter()
    let queue = OperationQueue()
    queue.isSuspended = true
    let session = URLSession(configuration: .ephemeral, delegate: router, delegateQueue: queue)

    defer {
        queue.isSuspended = false
        session.invalidateAndCancel()
    }

    let completed = Mutex(false)
    let run = Task {
        withUnsafeCurrentTask { $0?.cancel() }

        defer { completed.withLock { $0 = true } }

        return try await router.run(
            URLRequest(url: .constant("https://example.invalid/file")),
            ceiling: DownloadCeiling(limitBytes: 8), onProgress: { _, _ in }, in: session
        )
    }
    await until("pre-cancellation to finish without a delegate", within: 2) { completed.withLock { $0 } }
    queue.isSuspended = false
    await #expect {
        _ = try await run.value
    } throws: { error in
        (error as? URLError)?.code == .cancelled
    }
}
