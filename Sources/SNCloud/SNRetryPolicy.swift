// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// The wait between attempts. A separate type so that tests do not really sleep.
public protocol SNSleeping: Sendable {
    /// Pauses for `duration`, throwing if the task is cancelled first.
    func sleep(for duration: Duration) async throws
}

/// The sleeper that really waits, using `Task.sleep`.
public struct SNSystemSleeper: SNSleeping {
    /// Creates the sleeper.
    public init() {}

    /// Waits `duration` and throws `CancellationError` if cancelled.
    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// When to repeat a request and after how long.
public struct SNRetryPolicy: Sendable {
    /// Attempts in total, the first one included.
    public var maxAttempts: Int
    /// The delay before the second attempt.
    public var baseDelay: Duration
    /// How many times over the delay grows.
    public var multiplier: Double
    /// The delay ceiling: a server that asks to wait an hour must not hang the
    /// caller — better to return the error and try again on schedule.
    public var maxDelay: Duration
    /// The random spread around the computed delay, as a fraction of it, so
    /// that several requests failed by one hiccup do not come back in step.
    public var jitter: Double

    /// Creates a policy; the defaults are three attempts, 300 ms growing threefold, capped at 20 s, with 20% jitter.
    public init(
        maxAttempts: Int = 3,
        baseDelay: Duration = .milliseconds(300),
        multiplier: Double = 3,
        maxDelay: Duration = .seconds(20),
        jitter: Double = 0.2
    ) {
        self.maxAttempts = maxAttempts
        self.baseDelay = baseDelay
        self.multiplier = multiplier
        self.maxDelay = maxDelay
        self.jitter = jitter
    }

    /// The policy a client uses unless the host supplies another.
    public static let `default` = SNRetryPolicy()

    /// Whether `error` may go through on a second try of a request that is
    /// safe to send twice.
    ///
    /// Only the network, a 5xx and an explicit request to wait. Everything the
    /// envelope says is the service's considered answer — a wrong password does
    /// not become right by being sent again, and the account locks after six.
    public func shouldRetry(_ error: SNError) -> Bool {
        switch error {
        case .transport, .rateLimited:
            true
        case .http(let status, _):
            (500...599).contains(status)
        case .notLoggedIn, .sessionExpired, .invalidCredentials, .accountLocked,
            .verificationRequired, .invalidVerificationCode, .noVerificationPending,
            .alreadyExists, .notFound, .syncLocked, .rejected, .malformedResponse,
            .checksumMismatch, .oversizedResponse:
            false
        }
    }

    /// Whether `error` may be retried on a request that changes something.
    ///
    /// Narrower than `shouldRetry`, and the narrowness is the point. A move, a
    /// copy or a new folder that met a 5xx or a dropped connection may well
    /// have been carried out — the answer is what was lost — and sending it
    /// again copies a thousand files twice or fails with `E0322` over a folder
    /// the first attempt made. A 429 is the one refusal that says the request
    /// was not acted on.
    public func shouldRetryChange(_ error: SNError) -> Bool {
        if case .rateLimited = error { return true }

        return false
    }

    /// The delay before attempt number `attempt` (numbered from 1). The
    /// server's `Retry-After` outranks the formula and gets no jitter, but is
    /// held under the ceiling too. The arithmetic is the same as
    /// `RetryPolicy.delay` in RMCloud, and should stay so.
    public func delay(
        beforeAttempt attempt: Int,
        retryAfter: TimeInterval?,
        random: (ClosedRange<Double>) -> Double = { .random(in: $0) }
    ) -> Duration {
        // Clamped as numbers, before any becomes a `Duration`: the header is
        // the server's to write, and `.seconds(_:)` traps on an infinite, NaN
        // or enormous value instead of saturating. A negative or NaN
        // multiplier or jitter counts as zero for the same reason: a policy is
        // the caller's to build, and nothing it holds may make a delay
        // negative or unrepresentable.
        guard maxDelay > .zero else { return .zero }

        let ceiling = maxDelay.snSeconds
        func bounded(_ seconds: Double) -> Duration {
            seconds >= ceiling ? maxDelay : .seconds(max(0, seconds))
        }

        // An explicit zero is the server saying "now", and is honoured; only
        // a missing, unreadable or negative value leaves it to the formula.
        if let retryAfter, retryAfter >= 0 {
            return bounded(retryAfter)
        }

        guard baseDelay > .zero else { return .zero }

        let exponent = max(2, attempt) - 2
        let seconds = max(0, min(baseDelay.snSeconds * pow(max(0, multiplier), Double(exponent)), ceiling))
        let spread = seconds * max(0, jitter)

        // Random sampling requires a finite width even for a caller-supplied policy.
        guard (spread * 2).isFinite else { return bounded(seconds) }

        let delay = seconds + random(-spread...spread)
        return delay.isFinite ? bounded(delay) : maxDelay
    }
}

/// Duration arithmetic for the retry delays.
extension Duration {
    /// Seconds as a number, for delay arithmetic. Internal and prefixed: `RMCloud`
    /// publishes `seconds` on the same type, and two public extensions of one
    /// name collide in any module that imports both.
    var snSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

/// Run an operation with retries according to a policy and a rule for which
/// errors are worth another attempt.
///
/// Returns the result of the first successful attempt; when the attempts run
/// out it throws the last error rather than one of its own: the caller needs
/// the reason, not the fact of exhaustion.
func withRetry<T>(
    policy: SNRetryPolicy,
    sleeper: any SNSleeping,
    retrying: (SNError) -> Bool,
    operation: () async throws -> T
) async throws -> T {
    var attempt = 1

    while true {
        do {
            return try await operation()
        } catch let error as SNError {
            guard attempt < policy.maxAttempts, retrying(error) else { throw error }

            var retryAfter: TimeInterval?
            if case .rateLimited(let interval) = error { retryAfter = interval }

            attempt += 1
            try await sleeper.sleep(for: policy.delay(beforeAttempt: attempt, retryAfter: retryAfter))
        }
    }
}
