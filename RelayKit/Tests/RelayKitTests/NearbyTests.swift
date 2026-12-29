//
//  NearbyTests.swift
//  RelayKitTests
//
//  Bluetooth messaging (docs/NEARBY.md) with the radio replaced by one in
//  memory: the link's handshake and encryption, who recognises whom, sending
//  to a contact, bridging and its limits, and when a phone counts as cut off.
//

import CryptoKit
import Foundation
import Testing

@testable import RelayKit

// MARK: - A radio in memory

@MainActor
private final class MemoryChannel: NearbyChannel {
    let isInitiator: Bool
    let peripheralId: UUID?
    var queuedBytes = 0
    /// Bytes that came before anyone was listening.
    var early: Data?
    var onReceive: ((Data) -> Void)? {
        didSet {
            guard let early, let onReceive else { return }
            self.early = nil
            onReceive(early)
        }
    }
    var onDrained: (() -> Void)?
    var onClose: (() -> Void)?
    weak var other: MemoryChannel?
    var isOpen = true
    /// Everything this side put on the air.
    var sent = Data()
    /// Changes bytes on their way, to play an attacker.
    var tamper: ((Data) -> Data)?

    init(isInitiator: Bool, peripheralId: UUID?) {
        self.isInitiator = isInitiator
        self.peripheralId = peripheralId
    }

    static func pair(peripheral: UUID = UUID()) -> (MemoryChannel, MemoryChannel) {
        let a = MemoryChannel(isInitiator: true, peripheralId: peripheral)
        let b = MemoryChannel(isInitiator: false, peripheralId: nil)
        a.other = b
        b.other = a
        links.append((a, b))
        return (a, b)
    }
    /// Keeps both ends alive.
    static var links: [(MemoryChannel, MemoryChannel)] = []

    func write(_ data: Data) {
        guard isOpen else { return }
        sent.append(data)
        let data = tamper?(data) ?? data
        queuedBytes += data.count
        Task { @MainActor in
            // Delivered in uneven pieces, as Bluetooth packets would be.
            var rest = data
            while !rest.isEmpty {
                self.other?.onReceive?(Data(rest.prefix(180)))
                rest = Data(rest.dropFirst(180))
            }
            self.queuedBytes -= data.count
            self.onDrained?()
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        Task { @MainActor in
            self.other?.isOpen = false
            self.other?.onClose?()
        }
    }
}

/// Phones within range of each other.
@MainActor
private final class Air {
    var radios: [MemoryRadio] = []
    /// Every connection made here.
    var channels: [MemoryChannel] = []
    /// They met, and found nothing to do for each other.
    var hasClosedEveryLink: Bool { !channels.isEmpty && channels.allSatisfy { !$0.isOpen } }

    func meet() {
        for scanner in radios where scanner.isScanning {
            for found in radios where found !== scanner && found.isAdvertising {
                guard scanner.shouldConnect?(found.id) == true else { continue }
                let (a, b) = MemoryChannel.pair(peripheral: found.id)
                channels += [a, b]
                found.onChannel?(b)
                scanner.onChannel?(a)
            }
        }
    }
}

@MainActor
private final class MemoryRadio: NearbyRadio {
    let id = UUID()
    var availability = NearbyAvailability.ready
    var onAvailabilityChange: (() -> Void)?
    var onChannel: ((any NearbyChannel) -> Void)?
    var shouldConnect: ((UUID) -> Bool)?
    var isAdvertising = false
    var isScanning = false
    func setAdvertising(_ on: Bool) { isAdvertising = on }
    func setScanning(_ on: Bool) { isScanning = on }
    func stop() { isAdvertising = false; isScanning = false }
}

private struct Person {
    let name: String
    let key = Curve25519.KeyAgreement.PrivateKey()

    func contact(_ other: Person) -> NearbyContact {
        let agreement = try! key.sharedSecretFromKeyAgreement(with: other.key.publicKey).withUnsafeBytes { Data($0) }
        return NearbyContact(id: other.name, secret: NearbyContact.secret(fromIdentityAgreement: agreement))
    }
}

@MainActor
private final class Phone: NearbyEngineDelegate {
    let radio = MemoryRadio()
    let engine: NearbyEngine
    var contacts: [NearbyContact]
    var received: [(from: String, envelope: Data)] = []
    var linked: [String] = []
    var stores = true

    init(_ air: Air, device: UInt32 = 1, contacts: [NearbyContact] = [], cutOff: Bool,
         timing: NearbyLink.Timing = .init()) {
        self.contacts = contacts
        engine = NearbyEngine(radio: radio, deviceId: device, timing: timing)
        engine.delegate = self
        engine.start()
        engine.reachabilityChanged(isCutOff: cutOff, hasServer: !cutOff)
        air.radios.append(radio)
    }

    func nearbyContacts() -> [NearbyContact] { contacts }
    func nearbyReceived(envelope: Data, from contact: String) async -> Bool {
        if stores { received.append((contact, envelope)) }
        return stores
    }
    func nearbyLinked(contact: String) { linked.append(contact) }
    func nearbyChanged() {}
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<4000 { // long enough for a busy CI machine
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

// MARK: - Links

@MainActor
struct NearbyLinkTests {
    private let ann = Person(name: "ann")
    private let bob = Person(name: "bob")
    private let eve = Person(name: "eve")

    @Test func contactsRecogniseEachOtherAndExchangeMessages() async throws {
        let air = Air()
        let a = Phone(air, device: 1, contacts: [ann.contact(eve), ann.contact(bob)], cutOff: true)
        let b = Phone(air, device: 7, contacts: [bob.contact(ann)], cutOff: false)
        air.meet()
        #expect(await eventually { a.linked == ["bob"] && b.linked == ["ann"] })
        #expect(await eventually { a.engine.remoteDevice(of: "bob") == 7 && b.engine.remoteDevice(of: "ann") == 1 })

        let envelope = Data((0..<5000).map { UInt8(truncatingIfNeeded: $0) })
        #expect(await a.engine.send(envelope: envelope, to: "bob"))
        #expect(b.received.map(\.from) == ["ann"] && b.received.first?.envelope == envelope)
        #expect(await b.engine.send(envelope: Data([1]), to: "ann"))
        #expect(await !a.engine.send(envelope: Data([1]), to: "eve"))
        #expect(await !a.engine.send(envelope: Data(count: NearbyLink.maxEnvelope + 1), to: "bob"))
    }

    @Test func notStoredIsNotConfirmed() async {
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: true)
        let b = Phone(air, contacts: [bob.contact(ann)], cutOff: false)
        b.stores = false
        air.meet()
        #expect(await eventually { !a.linked.isEmpty })
        #expect(await !a.engine.send(envelope: Data([1]), to: "bob"))
    }

    /// Knowing someone isn't enough: each must be willing to talk to the other
    /// (a blocked person, or a message request, is left out of the list).
    @Test func bothMustListTheOther() async {
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: true)
        let b = Phone(air, contacts: [bob.contact(eve)], cutOff: false)
        air.meet()
        #expect(await eventually { air.hasClosedEveryLink })
        #expect(a.engine.linkedContacts.isEmpty && b.engine.linkedContacts.isEmpty)
        #expect(await !a.engine.send(envelope: Data([1]), to: "bob"))
    }

    /// Someone who knows only a person's public key can't be recognised as them.
    @Test func strangerCannotPoseAsAContact() async {
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: true)
        // Eve's own agreement with Ann, under Bob's name.
        let fake = NearbyContact(id: "ann", secret: eve.contact(ann).secret)
        let e = Phone(air, contacts: [fake], cutOff: false)
        air.meet()
        #expect(await eventually { air.hasClosedEveryLink })
        #expect(a.engine.linkedContacts.isEmpty && e.engine.linkedContacts.isEmpty)
    }

    /// Someone between two contacts, with a link to each, can't join them up:
    /// the tags are made for one connection only.
    @Test func tagsAreUselessOnAnotherConnection() throws {
        let a = NearbyHandshake(isInitiator: true), m1 = NearbyHandshake(isInitiator: false)
        let m2 = NearbyHandshake(isInitiator: true), b = NearbyHandshake(isInitiator: false)
        let ka = try a.finish(theirHello: m1.hello)
        let kb = try b.finish(theirHello: m2.hello)
        let offer = NearbyHandshake.offer([ann.contact(bob)], transcript: ka.transcript)
        #expect(NearbyHandshake.recognise(offer: offer, contacts: [bob.contact(ann)], transcript: ka.transcript)?.id == "ann")
        #expect(NearbyHandshake.recognise(offer: offer, contacts: [bob.contact(ann)], transcript: kb.transcript) == nil)
        // And even with the connection's own keys, the contact secret is needed.
        let km = try m1.finish(theirHello: a.hello)
        var sender = ka.bound(to: ann.contact(bob)), listener = km
        let sealed = try sender.seal(Data("hi".utf8))
        #expect(throws: (any Error).self) { try listener.open(sealed) }
    }

    @Test func offerSizeHidesHowManyContacts() throws {
        let t = Data(count: 32)
        let many = (0..<400).map { NearbyContact(id: "\($0)", secret: SymmetricKey(size: .bits256)) }
        #expect(NearbyHandshake.offer([], transcript: t).count == 4096)
        #expect(NearbyHandshake.offer(many, transcript: t).count == 4096)
    }

    @Test func tamperingClosesTheLink() async {
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: true)
        let b = Phone(air, contacts: [bob.contact(ann)], cutOff: false)
        air.meet()
        #expect(await eventually { !a.linked.isEmpty && !b.linked.isEmpty })
        for c in air.channels { c.tamper = { var d = $0; d[d.count - 1] ^= 1; return d } }
        #expect(await !a.engine.send(envelope: Data([1, 2, 3]), to: "bob"))
        #expect(b.received.isEmpty)
        #expect(await eventually { b.engine.linkedContacts.isEmpty && a.engine.linkedContacts.isEmpty })
    }

    @Test func reflectedHelloIsRefused() {
        let a = NearbyHandshake(isInitiator: true)
        #expect(throws: (any Error).self) { try a.finish(theirHello: a.hello) }
        #expect(throws: (any Error).self) { try a.finish(theirHello: Data(count: 36)) }
    }

    @Test func garbageIsDropped() async {
        for size in [1, 36, 37, 500, 5000] {
            let (x, y) = MemoryChannel.pair()
            let link = NearbyLink(channel: y, contacts: [], deviceId: 1, status: .init(isCutOff: true))
            link.start()
            x.write(NearbyHandshake(isInitiator: true).hello + NearbyHandshake.randomBytes(size))
            // The shortest just looks unfinished, so it isn't closed yet.
            try? await Task.sleep(for: .milliseconds(100))
            #expect(!link.isReady)
        }
    }

    /// Two contacts who both have no signal may connect to each other at once.
    /// Neither link is ended, as that can take the other with it.
    @Test func bothPhonesConnectingAtOnceWorks() async {
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: true)
        let b = Phone(air, contacts: [bob.contact(ann)], cutOff: true)
        air.meet()
        #expect(air.channels.count == 4)
        #expect(await eventually { a.linked.count == 2 && b.linked.count == 2 })
        #expect(a.engine.linkedContacts == ["bob"] && b.engine.linkedContacts == ["ann"])
        #expect(await a.engine.send(envelope: Data([1]), to: "bob"))
        #expect(await b.engine.send(envelope: Data([2]), to: "ann"))
        #expect(air.channels.allSatisfy { $0.isOpen })
    }

    /// The other phone's hello can be waiting before we've said ours.
    @Test func helloAlreadyWaiting() async {
        let (x, y) = MemoryChannel.pair()
        let hello = NearbyHandshake(isInitiator: false).hello
        x.early = hello
        let link = NearbyLink(channel: x, contacts: [], deviceId: 1, status: .init(isCutOff: true))
        link.start()
        #expect(x.sent.prefix(4) == NearbyHandshake.magic)
        #expect(x.sent.count > NearbyHandshake.helloLength)
        _ = y
    }

    @Test func blockingDropsTheLink() async {
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: true)
        let b = Phone(air, contacts: [bob.contact(ann)], cutOff: false)
        air.meet()
        #expect(await eventually { !b.linked.isEmpty })
        b.contacts = []
        b.engine.contactsChanged()
        #expect(b.engine.linkedContacts.isEmpty)
        #expect(await !a.engine.send(envelope: Data([1]), to: "bob"))
    }

    @Test func twoPhonesWithSignalNeverConnect() async {
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: false)
        let b = Phone(air, contacts: [bob.contact(ann)], cutOff: false)
        #expect(!a.radio.isAdvertising && !b.radio.isAdvertising)
        air.meet()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(a.linked.isEmpty && b.linked.isEmpty)
    }

    @Test func offMeansOff() async {
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: true)
        let b = Phone(air, contacts: [bob.contact(ann)], cutOff: false)
        air.meet()
        #expect(await eventually { !a.linked.isEmpty })
        a.engine.settings.isOn = false
        #expect(!a.radio.isAdvertising && !a.radio.isScanning && a.engine.linkedContacts.isEmpty)
        #expect(await eventually { b.engine.linkedContacts.isEmpty })
    }

    /// With a connection, the radio listens for a quarter of the time, unless
    /// a chat with an undelivered text is open.
    @Test func scansInBursts() {
        let air = Air()
        let a = Phone(air, cutOff: false)
        let start = Date()
        a.engine.tick(now: start.addingTimeInterval(1))
        #expect(a.radio.isScanning)
        a.engine.tick(now: start.addingTimeInterval(10))
        #expect(!a.radio.isScanning)
        a.engine.isEager = true
        a.engine.tick(now: start.addingTimeInterval(11))
        #expect(a.radio.isScanning)
    }
}

// MARK: - Who connects

struct NearbyMeetingTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let phone = UUID()

    @Test func onlyOneOfTwoConnects() {
        for _ in 0..<50 {
            var a = NearbyMeeting(), b = NearbyMeeting()
            let aGoes = a.shouldConnect(to: phone, token: b.token, isAdvertising: true, hasIncoming: false, now: t0)
            let bGoes = b.shouldConnect(to: phone, token: a.token, isAdvertising: true, hasIncoming: false, now: t0)
            #expect(aGoes != bGoes)
        }
    }

    @Test func aPhoneWithSignalAlwaysConnects() {
        var a = NearbyMeeting(token: "zzzzzzzz")
        let goes = a.shouldConnect(to: phone, token: "aaaaaaaa", isAdvertising: false, hasIncoming: false, now: t0)
        #expect(goes)
    }

    @Test func takesOverIfTheOtherNeverConnects() {
        var a = NearbyMeeting(token: "zzzzzzzz")
        func go(_ s: TimeInterval, incoming: Bool = false) -> Bool {
            a.shouldConnect(to: phone, token: "aaaaaaaa", isAdvertising: true, hasIncoming: incoming, now: t0.addingTimeInterval(s))
        }
        let early = go(0) || go(11)
        #expect(!early)
        let late = go(13)
        #expect(late)
        // They did connect: the wait starts again once they're gone.
        let connected = go(14, incoming: true) || go(20)
        #expect(!connected)
    }

    @Test func missingTokenWaitsForIt() {
        var a = NearbyMeeting(token: "aaaaaaaa")
        let first = a.shouldConnect(to: phone, token: nil, isAdvertising: true, hasIncoming: false, now: t0)
        #expect(!first)
        let later = a.shouldConnect(to: phone, token: nil, isAdvertising: true, hasIncoming: false, now: t0.addingTimeInterval(3))
        #expect(later)
    }
}

// MARK: - Cut off or not

struct ServerReachabilityTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    @Test func losingTheNetworkTakesTwoSeconds() {
        var r = ServerReachability(now: t0)
        r.pathChanged(satisfied: false, now: at(0))
        r.tick(now: at(1))
        #expect(!r.isCutOff && !r.hasServer)
        r.tick(now: at(2))
        #expect(r.isCutOff)
    }

    @Test func aBlipIsNotCutOff() {
        var r = ServerReachability(now: t0)
        r.pathChanged(satisfied: false, now: at(0))
        r.pathChanged(satisfied: true, now: at(1))
        r.tick(now: at(5))
        #expect(!r.isCutOff && r.hasServer)
    }

    /// Bars, but nothing gets through: the crowded-stadium case.
    @Test func aFailedCheckIsCutOff() {
        var r = ServerReachability(now: t0)
        #expect(!r.wantsProbe(lastFailure: nil, now: at(20)))
        #expect(r.wantsProbe(lastFailure: at(19), now: at(20)))
        #expect(r.wantsProbe(lastFailure: nil, now: at(46)))
        r.probeStarted(now: at(20))
        r.probeFailed(startedAt: at(20))
        #expect(r.isCutOff && !r.hasServer)
        #expect(!r.wantsProbe(lastFailure: nil, now: at(25)))
        #expect(r.wantsProbe(lastFailure: nil, now: at(31)))
    }

    @Test func backToNormalNeedsTwoAnswersTenSecondsApart() {
        var r = ServerReachability(now: t0)
        r.probeFailed(startedAt: at(0))
        r.answered(at: at(20))
        #expect(r.isCutOff && r.hasServer)
        r.answered(at: at(25))
        #expect(r.isCutOff)
        r.answered(at: at(31))
        #expect(!r.isCutOff && r.hasServer)
    }

    @Test func aFailureStartsTheWaitAgain() {
        var r = ServerReachability(now: t0)
        r.probeFailed(startedAt: at(0))
        r.answered(at: at(20))
        r.probeFailed(startedAt: at(22))
        #expect(!r.hasServer)
        r.answered(at: at(35))
        #expect(r.isCutOff)
    }

    @Test func anAnswerDuringAFailingCheckWins() {
        var r = ServerReachability(now: t0)
        r.answered(at: at(5))
        r.probeFailed(startedAt: at(3))
        #expect(!r.isCutOff)
    }
}
