//
//  ServerReachability.swift
//  RelayKit
//
//  Whether this phone can really reach the relay, as opposed to whether iOS
//  thinks it has a network. A crowded cell tower or a dead Wi-Fi network looks
//  "online" to iOS while nothing gets through. Shared by Bluetooth messaging
//  (docs/NEARBY.md) and meant for anything else that picks a route.
//

import Foundation

/// When the relay last answered this phone directly. Every tunnel answer, and
/// everything the WebSocket receives, counts; answers that came back through a
/// nearby phone's connection don't.
public final class ServerContact: @unchecked Sendable {
    public static let shared = ServerContact()

    private let lock = NSLock()
    private var answered: Date?
    private var failed: Date?

    public init() {}

    public var lastAnswer: Date? { lock.withLock { answered } }
    public var lastFailure: Date? { lock.withLock { failed } }

    public func noteAnswer(at date: Date = Date()) { lock.withLock { answered = date } }
    public func noteFailure(at date: Date = Date()) { lock.withLock { failed = date } }
}

/// Decides when the phone counts as cut off, and when it's back for good.
public struct ServerReachability: Sendable {
    /// No network at all for this long counts as cut off.
    public static let noPathAfter: TimeInterval = 2
    /// Back to normal once the relay has answered twice, this far apart.
    public static let steadyAfter: TimeInterval = 10
    /// How long a check may take before it has failed.
    public static let probeTimeout: TimeInterval = 10
    /// With nothing heard for this long, check. Longer than the WebSocket's
    /// 25-second ping, so a phone with a live socket never needs to.
    static let quietBeforeProbe: TimeInterval = 45
    static let probeEveryWhileCutOff: TimeInterval = 10

    private var pathDownSince: Date?
    private var lastAnswer: Date?
    private var lastProbe: Date?
    private var goodSince: Date?
    private var probeFailed = false
    private let startedAt: Date

    /// No signal, or only just back: look for nearby phones.
    public private(set) var isCutOff = false

    public init(now: Date = Date()) { startedAt = now }

    /// The last thing we know is that the relay answers.
    public var hasServer: Bool { pathDownSince == nil && !probeFailed && (!isCutOff || goodSince != nil) }

    public mutating func pathChanged(satisfied: Bool, now: Date = Date()) {
        if satisfied {
            if pathDownSince != nil { lastProbe = nil } // check the new network straight away
            pathDownSince = nil
        } else {
            if pathDownSince == nil { pathDownSince = now }
            goodSince = nil
        }
    }

    public mutating func answered(at date: Date) {
        guard date > (lastAnswer ?? .distantPast) else { return }
        lastAnswer = date
        // An answer that raced the network going away.
        guard pathDownSince == nil else { return }
        probeFailed = false
        if isCutOff {
            if let since = goodSince {
                if date.timeIntervalSince(since) >= Self.steadyAfter {
                    isCutOff = false
                    goodSince = nil
                }
            } else {
                goodSince = date
            }
        }
    }

    public mutating func probeStarted(now: Date = Date()) { lastProbe = now }

    public mutating func probeFailed(startedAt: Date) {
        // Something else got through while this check was failing.
        if let lastAnswer, lastAnswer > startedAt { return }
        probeFailed = true
        goodSince = nil
        isCutOff = true
    }

    /// Call about once a second.
    public mutating func tick(now: Date = Date()) {
        if let down = pathDownSince, now.timeIntervalSince(down) >= Self.noPathAfter {
            isCutOff = true
            goodSince = nil
        }
    }

    /// Time to ask the relay whether it's there. `lastFailure`: when a request
    /// last failed, which is reason enough to check.
    public func wantsProbe(lastFailure: Date?, now: Date = Date()) -> Bool {
        guard pathDownSince == nil else { return false }
        let sinceProbe = now.timeIntervalSince(lastProbe ?? .distantPast)
        guard sinceProbe >= Self.probeEveryWhileCutOff else { return false }
        if isCutOff { return true }
        let heard = max(lastAnswer ?? .distantPast, startedAt)
        if let lastFailure, lastFailure > heard { return true }
        return now.timeIntervalSince(heard) >= Self.quietBeforeProbe
    }
}
