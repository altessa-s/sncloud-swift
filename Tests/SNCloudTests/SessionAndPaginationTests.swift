// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization
import Testing

@testable import SNCloud

/// Pins that a later deleted row removes an earlier live row in the task, task list, group and digest listings.
@Test("A later tombstone wins over a live row in every marked listing", arguments: 0..<4)
func tombstones(_ kind: Int) async throws {
    let rows = kind < 2 ? (kind == 0 ? "scheduleTask" : "scheduleTaskGroup") : "summaryDOList"
    let id = kind < 2 ? (kind == 0 ? #""taskId":"one""# : #""taskListId":"one""#) : #""id":1"#
    let next = kind < 2 ? (kind == 0 ? "nextPageToken" : "pageToken") : "totalPages"
    let first = kind < 2 ? #""\#(next)":"2""# : #""totalPages":2"#
    let last = kind < 2 ? #""\#(next)":null"# : #""totalPages":2"#
    let script = ScriptedTransport([
        .ok(#"\#(first),"\#(rows)":[{\#(id),"title":"live","isDeleted":"N"}]"#),
        .ok(#"\#(last),"\#(rows)":[{\#(id),"title":"deleted","isDeleted":"Y"}]"#),
    ])
    let session = SNSession(transport: script, secrets: InMemorySecrets([.accessToken: liveToken]))

    switch kind {
    case 0: #expect(try await SNTaskClient(session: session).tasks().isEmpty)
    case 1: #expect(try await SNTaskClient(session: session).lists().isEmpty)
    case 2: #expect(try await SNDigestClient(session: session).groups().isEmpty)
    default: #expect(try await SNDigestClient(session: session).digests(in: "group").isEmpty)
    }

    #expect(script.calls.count == 2)
}

/// Pins that a web listing keeps the login generation it started with, so a login switch between pages fails.
@Test("Web paging retains its starting login across page boundaries")
func pageGeneration() async throws {
    let script = ScriptedTransport([.ok(#""randomCode":"r","timestamp":1"#), .ok(#""token":"new-token""#)])
    let (_, session, _) = loggedInClient(script)
    let client = SNClient(session: session)
    await #expect(throws: SNError.notLoggedIn) {
        _ = try await client.pages { page, generation in
            _ = try await session.accessToken(forGeneration: generation)

            if page == 1 {
                _ = try await session.logIn(account: "new@example.invalid", password: "synthetic")
            }

            return (entries: [1], total: Int64(2), pages: nil)
        }
    }
}

/// Pins the page ceiling of a web listing: a count past it fails, a count equal to it completes.
@Test("An endless web listing fails at its ceiling; the final allowed page may finish")
func pageCeiling() async throws {
    let (client, _, _) = loggedInClient(ScriptedTransport([]))
    await #expect(throws: SNError.malformedResponse("the listing ran past 10000 pages")) {
        _ = try await client.pages { _, _ in (entries: [1], total: nil, pages: Int64.max) }
    }
    let entries = try await client.pages { _, _ in
        (entries: [1], total: nil, pages: Int64(SNClient.pageCeiling))
    }
    #expect(entries.count == SNClient.pageCeiling)
}

/// Pins that a sync lock scope does not send the end request after the login changed, on success and on failure.
@Test("A sync scope cannot release another login's lock", arguments: [false, true])
func syncGeneration(_ fails: Bool) async throws {
    let script = ScriptedTransport([
        .ok(), .ok(#""randomCode":"r","timestamp":1"#), .ok(#""token":"new-token""#), .ok(),
    ])
    let session = SNSession(transport: script, secrets: InMemorySecrets([.accessToken: liveToken]))
    let client = SNDeviceClient(session: session)
    let expected: SNError = fails ? .invalidCredentials : .notLoggedIn
    await #expect(throws: expected) {
        try await client.withSyncLock { _ in
            _ = try await session.logIn(account: "new@example.invalid", password: "synthetic")

            if fails { throw SNError.invalidCredentials }
        }
    }
    #expect(!script.calls.contains { $0.url?.path.hasSuffix("synchronous/end") == true })
}

/// Secret store that wraps an in-memory store and can run a hook on token reads or fail chosen writes and discards.
private final class FaultInjectingSecrets: SNSecretStoring {
    /// Backing store holding a preexisting login.
    let base = InMemorySecrets([.accessToken: "old-token", .account: "old@example.invalid", .clientID: "synthetic"])
    /// One-shot action run the next time the access token is read.
    let onTokenRead = Mutex<(@Sendable () -> Void)?>(nil)
    /// Secret whose next write throws, if any.
    let failingWrite = Mutex<SNSecret?>(nil)
    /// Whether every discard throws.
    let failingDiscard = Mutex(false)

    /// Reads from the backing store, running and clearing the token-read hook first when the token is asked for.
    func secret(_ which: SNSecret) throws -> String? {
        let value = try base.secret(which)

        if which == .accessToken {
            let action = onTokenRead.withLock { action in
                defer { action = nil }

                return action
            }
            action?()
        }

        return value
    }

    /// Writes to the backing store unless this secret is set to fail.
    func keep(_ value: String, as which: SNSecret) throws {
        if failingWrite.withLock({ $0 == which }) { throw SNError.invalidCredentials }

        try base.keep(value, as: which)
    }

    /// Discards from the backing store unless discards are set to fail.
    func discard(_ which: SNSecret) throws {
        if failingDiscard.withLock({ $0 }) { throw SNError.invalidCredentials }

        try base.discard(which)
    }
}

/// Pins that the browser epoch is captured before the token is read, so a reset during the read ends the call.
@Test("The browser epoch is captured before fetching an authorized token")
func epochBeforeToken() async throws {
    let script = ScriptedTransport([.ok()])
    let secrets = FaultInjectingSecrets()
    let session = SNSession(transport: script, secrets: secrets)
    let browser = await session.channel.browser
    secrets.onTokenRead.withLock { action in
        action = {
            // Hold the session actor at token acquisition while the independent
            // browser actor resets, exactly the former suspension window.
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                await browser.forgetAll()
                done.signal()
            }
            #expect(done.wait(timeout: .now() + 5) == .success, "Browser reset must finish within five seconds")
        }
    }
    await #expect(throws: SNError.notLoggedIn) {
        _ = try await SNClient(session: session).list()
    }
    #expect(script.requests.isEmpty)
}

/// Pins that a failed write of the account or token leaves no token behind and ends the login.
@Test(
    "Failed credential writes never publish a mismatched or cached token", arguments: [SNSecret.account, .accessToken])
func credentialFailure(_ failing: SNSecret) async throws {
    let secrets = FaultInjectingSecrets()
    let script = ScriptedTransport([.ok(#""randomCode":"r","timestamp":1"#), .ok(#""token":"new-token""#)])
    let session = SNSession(transport: script, secrets: secrets)
    #expect(try await session.accessToken() == "old-token")
    secrets.failingWrite.withLock { $0 = failing }
    await #expect(throws: SNError.invalidCredentials) {
        _ = try await session.logIn(account: "new@example.invalid", password: "synthetic")
    }
    #expect(try secrets.secret(.accessToken) == nil)
    await #expect(throws: SNError.notLoggedIn) { _ = try await session.accessToken() }
}

/// Pins that a login that needs verification drops the previous account's token.
@Test("Pending verification clears the preceding account's authorization")
func pendingCredentials() async throws {
    let secrets = FaultInjectingSecrets()
    let script = ScriptedTransport([.ok(#""randomCode":"r","timestamp":1"#), .refused("E1760")])
    let session = SNSession(transport: script, secrets: secrets)
    _ = try await session.accessToken()
    #expect(try await session.logIn(account: "new@example.invalid", password: "synthetic") == .verificationRequired)
    await #expect(throws: SNError.notLoggedIn) { _ = try await session.accessToken() }
}

/// Pins that a failed token discard during login still resets the browser before the login aborts.
@Test("A failed token deletion still resets the browser before aborting login")
func loginDiscardFailure() async throws {
    let secrets = FaultInjectingSecrets()
    let script = ScriptedTransport([])
    let session = SNSession(transport: script, secrets: secrets)
    let browser = await session.channel.browser
    let epoch = await browser.epoch
    secrets.failingDiscard.withLock { $0 = true }
    await #expect(throws: SNError.invalidCredentials) {
        _ = try await session.logIn(account: "new@example.invalid", password: "synthetic")
    }
    #expect(await browser.epoch == epoch + 1)
    #expect(script.requests.isEmpty)
}

/// Pins that a refused password ends the previous login and clears its token.
@Test("A wrong password ends the preceding login as documented")
func failedRelogin() async throws {
    let secrets = FaultInjectingSecrets()
    let script = ScriptedTransport([.ok(#""randomCode":"r","timestamp":1"#), .refused("E0019")])
    let session = SNSession(transport: script, secrets: secrets)
    #expect(try await session.accessToken() == "old-token")
    await #expect(throws: SNError.invalidCredentials) {
        _ = try await session.logIn(account: "new@example.invalid", password: "synthetic")
    }
    #expect(try secrets.secret(.accessToken) == nil)
    await #expect(throws: SNError.notLoggedIn) { _ = try await session.accessToken() }
}

/// Pins that logout clears the stored secrets and resets the browser even when reading the token fails.
@Test("Logout still clears local state when reading the stored token fails")
func logoutReadFailure() async throws {
    /// Secret store whose access token read throws and whose other operations use an in-memory store.
    struct UnreadableToken: SNSecretStoring {
        /// Backing store for the operations that work.
        let store = InMemorySecrets([.accessToken: "synthetic", .account: "user@example.invalid"])
        /// Throws for the access token and reads every other secret from the backing store.
        func secret(_ which: SNSecret) throws -> String? {
            if which == .accessToken { throw CocoaError(.fileReadNoPermission) }

            return try store.secret(which)
        }
        /// Forwards the write to the backing store.
        func keep(_ value: String, as which: SNSecret) throws { try store.keep(value, as: which) }
        /// Forwards the discard to the backing store.
        func discard(_ which: SNSecret) throws { try store.discard(which) }
    }

    let secrets = UnreadableToken()
    let session = SNSession(transport: ScriptedTransport([]), secrets: secrets)
    let epoch = await session.channel.browser.epoch
    await #expect(throws: CocoaError(.fileReadNoPermission)) { try await session.logOut() }
    #expect(try secrets.store.secret(.accessToken) == nil)
    #expect(try secrets.store.secret(.account) == nil)
    #expect(await session.channel.browser.epoch == epoch + 1)
}

/// Switch sessions after the channel has accepted the first response's epoch,
/// before the caller can use that response to construct its next request.
private final class SwitchingResponse: HTTPURLResponse, @unchecked Sendable {
    /// One-shot action run when the status code is first read.
    let switchOnce = Mutex<(@Sendable () -> Void)?>(nil)

    /// Runs and clears the one-shot action, then returns the real status code.
    override var statusCode: Int {
        let action = switchOnce.withLock { action in
            defer { action = nil }

            return action
        }
        action?()
        return super.statusCode
    }
}

/// The synchronous status getter waits for a session actor. Give the caller its own
/// queue so even a single cooperative worker stays available to perform the switch.
private final class ResponseExecutor: TaskExecutor {
    /// Private queue the executor runs jobs on.
    private let queue = DispatchQueue(label: "SNCloudTests.switching-response")

    /// Runs the job on the private queue instead of the cooperative pool.
    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// Transport that swaps the session's login while a response is being read.
private final class SwitchingTransport: SNTransporting {
    /// URL paths of the requests it has received.
    let paths = Mutex<[String]>([])
    /// Session whose login is replaced on the next response, taken once.
    let session = Mutex<SNSession?>(nil)
    /// Store holding the first login and receiving the replacement.
    let secrets = InMemorySecrets([.accessToken: "first"])
    /// Records the path and answers with a canned body whose status read replaces the login the first time.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        paths.withLock { $0.append(url.path) }
        let response = try #require(SwitchingResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))

        if let current = session.withLock({ session in
            defer { session = nil }

            return session
        }) {
            response.switchOnce.withLock { action in
                action = { [secrets] in
                    let done = DispatchSemaphore(value: 0)
                    Task.detached {
                        defer { done.signal() }

                        do {
                            try await current.forget()
                            try secrets.keep("replacement", as: .accessToken)
                        } catch {
                            Issue.record("could not replace the synthetic login: \(error)")
                        }
                    }
                    #expect(done.wait(timeout: .now() + 5) == .success)
                }
            }
        }

        let body =
            #"{"success":true,"summaryDOList":[{"id":42}],"#
            + #""userFileVOList":[{"id":42,"fileName":"sample","isFolder":"Y"}]}"#
        return (Data(body.utf8), response)
    }
}

/// Pins that folder, digest and group updates that depend on an earlier response fail if the login changed meanwhile.
@Test("Dependent folder and digest requests keep their starting login", arguments: ["folder", "digest", "group"])
func dependentRequestGeneration(_ operation: String) async throws {
    let transport = SwitchingTransport()
    let endpoints = SNEndpoints.privateCloud(.constant("https://cloud.invalid"))
    let session = SNSession(endpoints: endpoints, transport: transport, secrets: transport.secrets)
    transport.session.withLock { $0 = session }

    defer { transport.session.withLock { $0 = nil } }

    let id = SNDigestID(rawValue: 42)
    await #expect(throws: SNError.notLoggedIn) {
        try await withTaskExecutorPreference(ResponseExecutor()) {
            switch operation {
            case "folder": _ = try await SNClient(session: session).createFolder(named: "sample")
            case "digest":
                try await SNDigestClient(session: session).update(id, with: SNDigestDraft(content: "changed"))
            default: try await SNDigestClient(session: session).updateGroup(id, name: "changed")
            }
        }
    }
    #expect(transport.paths.withLock { $0.count } == 1)
}
