// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import RedactLog
import Testing

@testable import SNCloud

// MARK: - Contracts with what is already out there

/// The secret raw values and the case count are fixed, since they are the Keychain account names of stored items.
@Test("The secrets' names are Keychain accounts, and do not move")
func pinsTheSecretNames() {
    #expect(SNSecret.accessToken.rawValue == "accessToken")
    #expect(SNSecret.account.rawValue == "account")
    #expect(SNSecret.clientID.rawValue == "clientID")
    #expect(SNSecret.allCases.count == 3)
}

/// LogCategory.supernote keeps the raw value "supernote".
@Test("The log category is the one a log stream is filtered by")
func pinsTheLogCategory() {
    #expect(LogCategory.supernote.rawValue == "supernote")
}

// MARK: - Hosts

/// The official endpoints resolve to the app and web hosts, the China one to the .cn host, and only the web side of
/// the official cloud uses XSRF.
@Test("The official cloud is the apps' host and the web host; only the web one asks for XSRF")
func knowsWhoWantsXSRF() {
    #expect(
        SNEndpoints.official.app("file/2/files/list_folder").absoluteString
            == "https://viewer.supernote.com/api/file/2/files/list_folder")
    #expect(
        SNEndpoints.official.web("file/list/query").absoluteString == "https://cloud.supernote.com/api/file/list/query")
    #expect(SNEndpoints.official.webUsesXSRF)
    #expect(SNEndpoints.officialChina.appHost.host() == "viewer.supernote.com.cn")
    let nas = SNEndpoints.privateCloud(.constant("https://nas.example.com"))
    #expect(!nas.webUsesXSRF)
    #expect(nas.appHost == nas.webHost)
}

/// SNCLOUD_HOST is honoured for HTTPS and loopback HTTP and ignored for other plain HTTP, and SNCLOUD_XSRF=off
/// turns XSRF off.
@Test("A host override is taken only where a token may go")
func guardsTheHostOverride() {
    #expect(SNEndpoints.fromEnvironment([:]) == .official)
    let fake = SNEndpoints.fromEnvironment(["SNCLOUD_HOST": "https://fake.example.com"])
    #expect(fake.appHost.host() == "fake.example.com")
    #expect(fake.webHost.host() == "fake.example.com")
    #expect(SNEndpoints.fromEnvironment(["SNCLOUD_HOST": "http://127.0.0.1:8080"]).appHost.port == 8080)
    // Plain HTTP anywhere but the loopback hands the tokens to whoever is on the way.
    #expect(SNEndpoints.fromEnvironment(["SNCLOUD_HOST": "http://evil.example.com"]) == .official)
    #expect(!SNEndpoints.fromEnvironment(["SNCLOUD_XSRF": "off"]).webUsesXSRF)
}

// MARK: - Redirects

/// Following a redirect to another origin drops the token, XSRF and Cookie headers and keeps User-Agent; the same
/// origin keeps them.
@Test("Credentials do not follow a redirect off their origin")
func stripsCredentialsOffOrigin() throws {
    var request = URLRequest(url: .constant("https://storage.example.com/obj"))
    request.setValue("token", forHTTPHeaderField: "x-access-token")
    request.setValue("xsrf", forHTTPHeaderField: "X-XSRF-TOKEN")
    request.setValue("XSRF-TOKEN=xsrf", forHTTPHeaderField: "Cookie")
    request.setValue("ua", forHTTPHeaderField: "User-Agent")

    let away = try #require(Redirects.following(request, from: .constant("https://cloud.supernote.com/api/x")))
    #expect(away.value(forHTTPHeaderField: "x-access-token") == nil)
    #expect(away.value(forHTTPHeaderField: "X-XSRF-TOKEN") == nil)
    #expect(away.value(forHTTPHeaderField: "Cookie") == nil)
    #expect(away.value(forHTTPHeaderField: "User-Agent") == "ua")

    let home = try #require(Redirects.following(request, from: .constant("https://STORAGE.example.com:443/other")))
    #expect(home.value(forHTTPHeaderField: "x-access-token") == "token")
}

// MARK: - The wire log

/// Credential headers are tagged secret, credential-bearing login URLs are flagged, and URLs are logged without
/// their query values.
@Test("The wire log masks every credential header and never prints a login body")
func masksTheWire() {
    #expect(SNWireLog.tag(for: "x-access-token") == .secret)
    #expect(SNWireLog.tag(for: "X-XSRF-TOKEN") == .secret)
    #expect(SNWireLog.tag(for: "Cookie") == .secret)
    #expect(SNWireLog.tag(for: "Set-Cookie") == .secret)
    #expect(SNWireLog.tag(for: "Authorization") == .secret)
    // The official app's `channel` starts with the access token.
    #expect(SNWireLog.tag(for: "channel") == .secret)
    #expect(SNWireLog.tag(for: "Content-Type") == .public)

    #expect(
        SNWireLog.carriesCredentialBody(.constant("https://cloud.supernote.com/api/official/user/account/login/new")))
    #expect(SNWireLog.carriesCredentialBody(.constant("https://cloud.supernote.com/api/official/user/sms/login")))
    #expect(SNWireLog.carriesCredentialBody(.constant("https://viewer.supernote.com/api/user/mail/validcode")))
    #expect(SNWireLog.carriesCredentialBody(.constant("https://viewer.supernote.com/api/user/check/validcode")))
    #expect(!SNWireLog.carriesCredentialBody(.constant("https://cloud.supernote.com/api/file/list/query")))

    #expect(
        SNWireLog.safe(.constant("https://s3.example.com/obj?X-Amz-Signature=secret&a=b"))
            == "https://s3.example.com/obj (+2 query items)")
}

// MARK: - Retry policy

/// Network errors, 5xx and rate limits are retried for reads, only rate limits for changes, and credential or 4xx
/// errors never.
@Test("Only the network, a 5xx and an explicit wait are retried")
func retriesTransientFailures() {
    let policy = SNRetryPolicy.default
    #expect(policy.shouldRetry(.transport(code: -1009)))
    #expect(policy.shouldRetry(.http(status: 503, path: "/")))
    #expect(policy.shouldRetry(.rateLimited(retryAfter: nil)))
    #expect(!policy.shouldRetry(.invalidCredentials))
    #expect(!policy.shouldRetry(.rejected(code: "E0078", message: "")))
    #expect(!policy.shouldRetry(.http(status: 400, path: "/")))

    #expect(policy.shouldRetryChange(.rateLimited(retryAfter: 1)))
    #expect(!policy.shouldRetryChange(.http(status: 503, path: "/")))
    #expect(!policy.shouldRetryChange(.transport(code: -1001)))
}

/// A Retry-After wins over the computed delay up to maxDelay, and without it the delay is the base times the
/// multiplier per attempt.
@Test("The server's Retry-After outranks the formula, under the ceiling")
func honoursRetryAfter() {
    let policy = SNRetryPolicy.default
    #expect(policy.delay(beforeAttempt: 2, retryAfter: 3) == .seconds(3))
    #expect(policy.delay(beforeAttempt: 2, retryAfter: 3600) == policy.maxDelay)
    // 300 ms × 3, compared in seconds: the product is not exact in binary.
    #expect(abs(policy.delay(beforeAttempt: 3, retryAfter: nil, random: { _ in 0 }).snSeconds - 0.9) < 1e-9)
}

/// A Retry-After of zero gives a zero delay.
@Test("Retry-After zero schedules an immediate retry")
func retryAfterZero() {
    #expect(SNRetryPolicy.default.delay(beforeAttempt: 2, retryAfter: 0) == .zero)
}

/// Extreme attempts, negative or zero bases and a huge jitter produce delays that are never negative or above
/// maxDelay.
@Test("Retry arithmetic accepts boundary attempts and cannot form an invalid jitter range")
func retryParameterBounds() {
    let policy = SNRetryPolicy(baseDelay: .seconds(2), jitter: -1)
    #expect(policy.delay(beforeAttempt: .min, retryAfter: nil) == .seconds(2))
    let negative = SNRetryPolicy(baseDelay: .seconds(-1))
    #expect(negative.delay(beforeAttempt: 2, retryAfter: nil) == .zero)

    let zero = SNRetryPolicy(baseDelay: .zero)
    #expect(zero.delay(beforeAttempt: .max, retryAfter: nil) == .zero)
    #expect(zero.delay(beforeAttempt: .max, retryAfter: 3) == .seconds(3))

    let negativeMultiplier = SNRetryPolicy(baseDelay: .seconds(-1), multiplier: -2, jitter: 0)
    #expect(negativeMultiplier.delay(beforeAttempt: 3, retryAfter: nil) == .zero)

    let huge = SNRetryPolicy(baseDelay: .seconds(4), jitter: .greatestFiniteMagnitude)
    #expect(huge.delay(beforeAttempt: 2, retryAfter: nil) <= huge.maxDelay)
}
