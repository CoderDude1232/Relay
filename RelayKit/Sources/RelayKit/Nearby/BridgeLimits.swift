//
//  BridgeLimits.swift
//  RelayKit
//
//  What a phone will pass on to the relay for a nearby phone with no signal
//  ("bridging", docs/NEARBY.md). The request is one the other phone already
//  encrypted to the relay (RelayTunnel), so the helper can't read it, and can
//  only check its shape and count it. It goes to the relay's tunnel address
//  and nowhere else: this is not a general way onto the internet.
//

import Foundation

public enum BridgeRequest {
    /// Biggest request and answer carried, before encryption. Texts and the
    /// keys they need fit easily; photos don't, and wait for a signal.
    public static let maxPlaintext = 64 << 10
    public static let maxAnswerPlaintext = 128 << 10
    static let maxAnswer = 32 + maxAnswerPlaintext + 16

    /// Requests a phone with no signal may ask a helper to carry: what sending
    /// and receiving messages needs. Everything else waits, to keep helpers'
    /// data use small. The helper can't see or enforce this.
    static func isEligible(method: String, path: String, bodySize: Int) -> Bool {
        guard bodySize < maxPlaintext - 2048 else { return false }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "v1" else { return false }
        switch (method, parts[1]) {
        case ("POST", "messages"), ("GET", "queue"), ("POST", "send-tokens"), ("GET", "certificate"):
            return true
        case ("GET", "keys"):
            // /v1/keys/{account}[/sealed|/envelope]
            return parts.count == 3 || (parts.count == 4 && (parts[3] == "sealed" || parts[3] == "envelope"))
        default:
            return false
        }
    }
}

/// How much a phone does for others. Limits count per link and overall, since
/// a phone can come back as a stranger just by reconnecting.
public struct BridgeLimiter: Sendable {
    public struct Limits: Sendable {
        public var requestsAtOncePerLink = 2
        public var requestsAtOnce = 4
        /// Requests one link may make in a burst, then per second.
        public var burstPerLink = 20.0
        public var refillPerLink = 0.5
        public var burst = 40.0
        public var refill = 1.0
        /// Bytes, both ways, for one link and for everyone in a day.
        public var bytesPerLink = 2 << 20
        public var bytesPerDay = 10 << 20

        public init() {}
    }

    public enum Refusal: Sendable, Equatable { case notARelayRequest, tooBusy, usedUp }

    private struct Bucket {
        var tokens: Double
        var at: Date

        mutating func take(burst: Double, refill: Double, now: Date) -> Bool {
            tokens = min(burst, tokens + max(0, now.timeIntervalSince(at)) * refill)
            at = now
            guard tokens >= 1 else { return false }
            tokens -= 1
            return true
        }
    }

    private struct LinkUse {
        var bucket: Bucket
        var bytes = 0
        var running = 0
    }

    /// Kept across launches, so quitting the app doesn't reset the day.
    public struct DayUse: Sendable, Equatable, Codable {
        public var day: Int
        public var bytes: Int
        public init(day: Int = 0, bytes: Int = 0) {
            self.day = day
            self.bytes = bytes
        }
    }

    public let limits: Limits
    public private(set) var today: DayUse
    private var links: [UUID: LinkUse] = [:]
    private var overall: Bucket
    private var running = 0

    public init(limits: Limits = Limits(), today: DayUse = DayUse(), now: Date = Date()) {
        self.limits = limits
        self.today = today
        overall = Bucket(tokens: limits.burst, at: now)
    }

    private static func day(_ date: Date) -> Int { Int(date.timeIntervalSince1970 / 86_400) }

    private mutating func rollDay(_ now: Date) {
        let day = Self.day(now)
        // A clock set back mustn't hand out a second allowance.
        if day > today.day { today = DayUse(day: day, bytes: 0) }
    }

    /// Room for anything at all today; without it the phone stops offering.
    public mutating func hasRoom(now: Date = Date()) -> Bool {
        rollDay(now)
        return today.bytes < limits.bytesPerDay
    }

    /// Nil when the request may go; then call `finish` when it's done.
    public mutating func begin(link: UUID, request: Data, now: Date = Date()) -> Refusal? {
        guard RelayTunnel.isSealedRequest(request, maxPlaintext: BridgeRequest.maxPlaintext) else { return .notARelayRequest }
        rollDay(now)
        var use = links[link] ?? LinkUse(bucket: Bucket(tokens: limits.burstPerLink, at: now))
        guard today.bytes + request.count <= limits.bytesPerDay, use.bytes + request.count <= limits.bytesPerLink else { return .usedUp }
        guard running < limits.requestsAtOnce, use.running < limits.requestsAtOncePerLink else { return .tooBusy }
        let linkOK = use.bucket.take(burst: limits.burstPerLink, refill: limits.refillPerLink, now: now)
        guard linkOK, overall.take(burst: limits.burst, refill: limits.refill, now: now) else {
            links[link] = use
            return .tooBusy
        }
        use.running += 1
        use.bytes += request.count
        links[link] = use
        running += 1
        today.bytes += request.count
        return nil
    }

    public mutating func finish(link: UUID, answerBytes: Int, now: Date = Date()) {
        running = max(0, running - 1)
        rollDay(now)
        today.bytes += answerBytes
        guard var use = links[link] else { return }
        use.running = max(0, use.running - 1)
        use.bytes += answerBytes
        links[link] = use
    }

    public mutating func forget(link: UUID) { links[link] = nil }
}
