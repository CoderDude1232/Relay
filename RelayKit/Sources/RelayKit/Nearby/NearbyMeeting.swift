//
//  NearbyMeeting.swift
//  RelayKit
//
//  Which of two phones connects when each can see the other. Two phones with
//  no signal both advertise and both scan. If both connect, iOS runs the two
//  connections over one radio link, and ending either can take down both. So
//  each advertises a random token, and the phone with the lower one connects.
//

import Foundation

public struct NearbyMeeting {
    /// Random letters and digits, new each time Bluetooth messaging starts.
    /// Says nothing about who this is.
    public private(set) var token: String

    public static let tokenLength = 8
    /// The token comes in a second radio packet; wait this long for it.
    static let tokenWait: TimeInterval = 2
    /// The other phone should connect; if it hasn't after this long, we do.
    static let turnWait: TimeInterval = 12
    /// Not seen for this long: start the waits again.
    static let forgetAfter: TimeInterval = 30

    private struct Sighting { var first: Date; var last: Date }
    private var sightings: [UUID: Sighting] = [:]

    public init(token: String = NearbyMeeting.randomToken()) { self.token = token }

    public static func randomToken() -> String {
        let letters = Array("abcdefghijkmnpqrstuvwxyz23456789")
        return String((0..<tokenLength).map { _ in letters.randomElement()! })
    }

    public mutating func startOver() { self = NearbyMeeting() }

    /// A scan saw phone `id`. `hasIncoming`: some phone is connected to us, or
    /// has been a moment ago; it may well be this one.
    public mutating func shouldConnect(to id: UUID, token theirs: String?, isAdvertising: Bool, hasIncoming: Bool,
                                       now: Date = Date()) -> Bool {
        // They can't see us, so it's up to us.
        guard isAdvertising else { return true }
        var seen = sightings[id] ?? Sighting(first: now, last: now)
        if hasIncoming || now.timeIntervalSince(seen.last) > Self.forgetAfter { seen.first = now }
        seen.last = now
        sightings[id] = seen
        if sightings.count > 200 { sightings = sightings.filter { now.timeIntervalSince($0.value.last) <= Self.forgetAfter } }
        let waited = now.timeIntervalSince(seen.first)
        guard let theirs, theirs.count == Self.tokenLength, theirs != token else { return waited >= Self.tokenWait }
        return token < theirs || waited >= Self.turnWait
    }
}
