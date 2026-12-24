// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization
import Testing

@testable import SNCloud

/// Canned reply to the password challenge, carrying the salt and a fixed timestamp.
private let challenge = ScriptedTransport.Reply.ok(#""randomCode":"testSalt","timestamp":946684801234"#)

/// Returns an in-memory secret store holding only the client identifier.
private func freshSecrets() -> InMemorySecrets {
    InMemorySecrets([.clientID: testClientID])
}

/// Pins that a login queries the challenge and then logs in on the apps' host as an app, with device headers, and keeps
/// the token and trimmed account.
@Test("A login is the official app's: on the apps' host, as an app, with the device in the headers")
func logsIn() async throws {
    let transport = ScriptedTransport([challenge, .ok(#""token":"\#(liveToken)""#)])
    let secrets = freshSecrets()
    let session = SNSession(transport: transport, secrets: secrets)

    #expect(try await session.logIn(account: " a@example.com ", password: "correct horse") == .loggedIn)

    let calls = transport.calls
    #expect(
        calls.map(\.url?.absoluteString) == [
            "https://viewer.supernote.com/api/official/user/query/random/code",
            "https://viewer.supernote.com/api/official/user/account/login/new",
        ])
    #expect(transport.handshakes == 0, "the apps' host was asked for an XSRF token")

    let salt = calls[0].jsonBody
    #expect(salt["account"] as? String == "a@example.com")
    #expect(salt["countryCode"] is NSNull, "the app sends countryCode as an explicit null")

    let login = calls[1].jsonBody
    #expect(login["account"] as? String == "a@example.com")
    #expect(login["password"] as? String == "250c1bf6d6911e208059ca108051b4f8946aca59a305752d4ded843743639e98")
    #expect(login["timestamp"] as? Int64 == 946_684_801_234)
    #expect(login["equipment"] as? Int == 2)
    #expect(login["loginMethod"] as? Int == 2)
    #expect(login["language"] as? String == "EN")
    #expect(login["devices"] as? String == SNDeviceIdentity.currentPlatform)
    #expect(login["equipmentNo"] is NSNull)
    #expect(login["browser"] is NSNull)
    #expect(!String(decoding: calls[1].httpBody ?? Data(), as: UTF8.self).contains("correct horse"))

    for call in calls {
        #expect(call.value(forHTTPHeaderField: "version") == "202407")
        #expect(call.value(forHTTPHeaderField: "equipmentNo") == "\(SNDeviceIdentity.currentPlatform)_\(testClientID)")
        #expect(call.value(forHTTPHeaderField: "User-Agent") == "Dart/3.8 (dart:io)")
        #expect(call.value(forHTTPHeaderField: "channel") == nil, "channel went out before there was a token")
    }

    #expect(try secrets.secret(.accessToken) == liveToken)
    #expect(try secrets.secret(.account) == "a@example.com")
    #expect(try await session.isLoggedIn)
}

/// Pins that a phone login sends the country code in both calls and marks the login method as a phone.
@Test("A phone login names its country and says it is a phone")
func logsInWithAPhone() async throws {
    let transport = ScriptedTransport([challenge, .ok(#""token":"\#(liveToken)""#)])
    let session = SNSession(transport: transport, secrets: freshSecrets())
    _ = try await session.logIn(account: "5551234", password: "pw", countryCode: 1)
    #expect(transport.calls[0].jsonBody["countryCode"] as? Int == 1)
    #expect(transport.calls[1].jsonBody["loginMethod"] as? Int == 1)
    #expect(transport.calls[1].jsonBody["countryCode"] as? Int == 1)
}

/// Pins that the client identifier is a lowercase UUID made once, kept across a forget and used in the device fields.
@Test("The installation's identifier is made once and outlives a logout")
func keepsTheClientID() async throws {
    let secrets = InMemorySecrets()
    let session = SNSession(transport: ScriptedTransport([]), secrets: secrets)
    let first = try await session.identity()
    #expect(UUID(uuidString: first.clientID) != nil)
    #expect(first.clientID == first.clientID.lowercased())
    try await session.forget()
    #expect(try await session.identity() == first)
    #expect(first.equipmentNo == "\(first.platform)-\(first.clientID)")
    #expect(first.equipmentHeader == "\(first.platform)_\(first.clientID)")
}

/// Pins that a private cloud login sends every request to the one configured host and asks for no XSRF token.
@Test("A private cloud is spoken to on its one host, with no XSRF")
func logsInToAPrivateCloud() async throws {
    let transport = ScriptedTransport([challenge, .ok(#""token":"\#(liveToken)""#)])
    let session = SNSession(
        endpoints: .privateCloud(.constant("http://192.168.1.10:8080")),
        transport: transport,
        secrets: freshSecrets()
    )
    _ = try await session.logIn(account: "a@example.com", password: "pw")
    #expect(transport.handshakes == 0)
    #expect(
        transport.calls.first?.url?.absoluteString == "http://192.168.1.10:8080/api/official/user/query/random/code")
}

/// Pins that a wrong password is reported as invalid credentials after two calls, with no retry or sleep.
@Test("A wrong password is said once and not asked again")
func refusesAWrongPassword() async throws {
    // The account locks after six; a retry would spend them.
    let transport = ScriptedTransport([challenge, .refused("E0019", "wrong password")])
    let sleeper = RecordingSleeper()
    let session = SNSession(transport: transport, secrets: freshSecrets(), sleeper: sleeper)
    await #expect(throws: SNError.invalidCredentials) {
        _ = try await session.logIn(account: "a@example.com", password: "nope")
    }
    #expect(transport.calls.count == 2)
    #expect(sleeper.delays.isEmpty)
    #expect(try await !session.isLoggedIn)
}

/// Pins the emailed code login: the code is sent and checked with its key, the token is stored only after the check,
/// and verifying again with nothing pending fails.
@Test("A login the service wants confirmed goes by emailed code, the way the app does it")
func logsInWithAnEmailedCode() async throws {
    let transport = ScriptedTransport([
        challenge,
        .refused("E1760", "verify"),
        .ok(#""validCodeKey":"key-42""#),
        .ok(),
        .ok(#""token":"\#(liveToken)""#),
    ])
    let secrets = freshSecrets()
    let session = SNSession(transport: transport, secrets: secrets)

    #expect(try await session.logIn(account: "user@example.com", password: "pw") == .verificationRequired)
    #expect(try secrets.secret(.accessToken) == nil)

    try await session.sendVerificationCode()
    let send = transport.calls[2]
    #expect(send.url?.path == "/api/user/mail/validcode")
    #expect(send.jsonBody["email"] as? String == "user@example.com")
    #expect(send.jsonBody["language"] as? String == "EN")

    try await session.verify(code: " 123456 ")
    let check = transport.calls[3]
    #expect(check.url?.path == "/api/user/check/validcode")
    #expect(check.jsonBody["validCode"] as? String == "123456")
    #expect(check.jsonBody["validCodeKey"] as? String == "key-42")
    let login = transport.calls[4]
    #expect(login.url?.path == "/api/user/sms/login")
    #expect(login.jsonBody["email"] as? String == "user@example.com")
    #expect(login.jsonBody["validCodeKey"] as? String == "key-42")
    #expect(login.jsonBody["equipment"] as? Int == 2)
    #expect(login.jsonBody["telephone"] is NSNull)
    #expect(try secrets.secret(.accessToken) == liveToken)

    await #expect(throws: SNError.noVerificationPending) { try await session.verify(code: "x") }
}

/// Pins that a rejected verification code keeps the login pending so a later correct code completes it.
@Test("A wrong code leaves the login pending for another try")
func keepsTheLoginPendingAfterAWrongCode() async throws {
    let transport = ScriptedTransport([
        challenge, .refused("E1760"), .ok(#""validCodeKey":"k""#),
        .refused("E1756"),
        .ok(), .ok(#""token":"\#(liveToken)""#),
    ])
    let session = SNSession(transport: transport, secrets: freshSecrets())
    _ = try await session.logIn(account: "user@example.com", password: "pw")
    try await session.sendVerificationCode()
    await #expect(throws: SNError.invalidVerificationCode) { try await session.verify(code: "wrong") }
    try await session.verify(code: "right")
    #expect(try await session.isLoggedIn)
}

/// Pins that asking for a verification code with no login awaiting one fails with no verification pending.
@Test("A code cannot be asked for without a login waiting for one")
func refusesACodeWithNothingPending() async throws {
    let session = SNSession(transport: ScriptedTransport([]), secrets: freshSecrets())
    await #expect(throws: SNError.noVerificationPending) { try await session.sendVerificationCode() }
}

/// Pins that an expired token is removed and reported as session expired while the account is kept.
@Test("A token past its own expiry is dropped and reported as an ended session")
func dropsAnExpiredToken() async throws {
    let dead = syntheticToken(claims: #"{"exp":1000}"#)
    let secrets = InMemorySecrets([.accessToken: dead, .account: "a@example.com"])
    let session = SNSession(transport: ScriptedTransport([]), secrets: secrets)
    #expect(try await !session.isLoggedIn)
    await #expect(throws: SNError.sessionExpired) { _ = try await session.accessToken() }
    #expect(try secrets.secret(.accessToken) == nil)
    #expect(try secrets.secret(.account) == "a@example.com")
}

/// Pins that logout clears the token and account but keeps the client identifier when the service answers 503.
@Test("Logging out forgets the token even when the service cannot be reached")
func forgetsOnLogoutWhateverTheServiceSays() async throws {
    let secrets = InMemorySecrets([.accessToken: liveToken, .account: "a@example.com", .clientID: testClientID])
    let session = SNSession(transport: ScriptedTransport([.init(status: 503)]), secrets: secrets)
    await #expect(throws: SNError.http(status: 503, path: "/api/user/logout")) { try await session.logOut() }
    #expect(try secrets.secret(.accessToken) == nil)
    #expect(try secrets.secret(.account) == nil)
    #expect(try secrets.secret(.clientID) == testClientID, "the installation's identity went with the session")
}

/// Pins that logout succeeds when the service says the session had already ended.
@Test("A session the service already ended logs out without complaint")
func logsOutOfAnEndedSession() async throws {
    let secrets = InMemorySecrets([.accessToken: liveToken])
    let session = SNSession(transport: ScriptedTransport([.refused("E0712")]), secrets: secrets)
    try await session.logOut()
    #expect(try secrets.secret(.accessToken) == nil)
}

/// Pins that a token is returned for a login generation only while it is current, and any token for no generation.
@Test("A token is handed over for a login only while that login is the current one")
func pinsATokenToItsLogin() async throws {
    let secrets = InMemorySecrets([.accessToken: liveToken, .account: "a@example.com"])
    let session = SNSession(transport: ScriptedTransport([]), secrets: secrets, sleeper: RecordingSleeper())
    let login = await session.loginGeneration()

    #expect(try await session.accessToken(forGeneration: login) == liveToken)
    // `forget()` begins the next login's turn, as `logIn` does.
    try await session.forget()
    try secrets.keep(liveToken, as: .accessToken)
    await #expect(throws: SNError.notLoggedIn) { try await session.accessToken(forGeneration: login) }
    #expect(try await session.accessToken(forGeneration: nil) == liveToken)
}

/// Pins that a session start time that cannot be represented makes the socket credentials fail.
@Test("An unrepresentable session start time fails when forming the channel")
func unrepresentableSessionStart() async throws {
    let session = SNSession(
        secrets: InMemorySecrets([.accessToken: liveToken]), now: { Date(timeIntervalSince1970: 1e20) })
    await #expect(throws: SNError.self) { _ = try await session.socketCredentials() }
}

/// A secret store whose `discard` always fails, standing in for a Keychain
/// that refuses to delete an item.
private final class StickySecrets: SNSecretStoring {
    /// Every value ever kept, by kind; nothing is ever taken out of it.
    private let storage: Mutex<[SNSecret: String]>

    /// Starts the store with `initial` already in it, so a test can begin
    /// logged in without a login exchange.
    init(_ initial: [SNSecret: String]) {
        storage = Mutex(initial)
    }

    /// Reads like a working store: whatever was kept, deleted or not.
    func secret(_ which: SNSecret) throws -> String? {
        storage.withLock { $0[which] }
    }

    /// Writes like a working store, replacing what was kept before.
    func keep(_ value: String, as which: SNSecret) throws {
        storage.withLock { $0[which] = value }
    }

    /// Refuses every delete with a permission error and keeps the value, as
    /// a Keychain that will not remove an item does.
    func discard(_ which: SNSecret) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}

/// Refuses a live token on a store that cannot delete it. Pins that
/// `invalidate` reports the failure, that the token stays in the store, and
/// that the session still treats it as gone: not logged in, and no token
/// handed to the next call. A store that can delete reports success.
@Test("A refused token the store cannot delete is still never sent again")
func aRefusedTokenTheStoreKeepsIsNotReused() async throws {
    let secrets = StickySecrets([.accessToken: liveToken, .account: "a@example.com"])
    let session = SNSession(transport: ScriptedTransport([]), secrets: secrets)
    #expect(try await session.accessToken() == liveToken)

    #expect(await session.invalidate(liveToken) == false, "a failed discard was reported as a drop")
    #expect(try secrets.secret(.accessToken) == liveToken)
    #expect(try await !session.isLoggedIn)
    #expect(try await session.expiry == nil)
    await #expect(throws: SNError.notLoggedIn) { _ = try await session.accessToken() }

    let deleting = InMemorySecrets([.accessToken: liveToken])
    let other = SNSession(transport: ScriptedTransport([]), secrets: deleting)
    #expect(await other.invalidate(liveToken))
    #expect(try deleting.secret(.accessToken) == nil)
}
