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
    var onReceive: ((Data) -> Void)?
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
        if isHeld { held.append(data) } else { deliver(data) }
    }

    /// Set while the radio is too busy to take anything.
    var isHeld = false {
        didSet {
            guard !isHeld else { return }
            for data in held { deliver(data) }
            held = []
        }
    }
    private var held: [Data] = []

    private func deliver(_ data: Data) {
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
    var whenReceived: (() -> Void)?
    var linked: [String] = []
    var stores = true
    var forwarded: [Data] = []
    var relay: ((Data) throws -> Data)?
    var savedUse: BridgeLimiter.DayUse?

    init(_ air: Air, device: UInt32 = 1, contacts: [NearbyContact] = [], cutOff: Bool, limits: BridgeLimiter.Limits = .init(),
         timing: NearbyLink.Timing = .init()) {
        self.contacts = contacts
        engine = NearbyEngine(radio: radio, deviceId: device, limiter: BridgeLimiter(limits: limits), timing: timing)
        engine.delegate = self
        engine.start()
        engine.reachabilityChanged(isCutOff: cutOff, hasServer: !cutOff)
        air.radios.append(radio)
    }

    func nearbyContacts() -> [NearbyContact] { contacts }
    func nearbyReceived(envelope: Data, from contact: String) async -> Bool {
        whenReceived?()
        if stores { received.append((contact, envelope)) }
        return stores
    }
    func nearbyLinked(contact: String) { linked.append(contact) }
    func nearbyForward(_ request: Data) async throws -> Data {
        forwarded.append(request)
        guard let relay else { throw URLError(.timedOut) }
        return try relay(request)
    }
    func nearbyChanged() {}
    func nearbyBridged(_ use: BridgeLimiter.DayUse) { savedUse = use }
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<4000 { // long enough for a busy CI machine
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// The right shape for the bridge; what's inside doesn't matter to it.
private func sealedRequest(_ size: Int = 500) throws -> Data {
    var request = URLRequest(url: URL(string: "https://api.relaymsg.app/v1/messages/sealed")!)
    request.httpMethod = "POST"
    request.httpBody = Data(repeating: 7, count: size)
    return try RelayTunnel.seal(request).message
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
        #expect(await eventually { a.engine.canCarry })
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
        #expect(await eventually { a.engine.canCarry })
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
            let link = NearbyLink(channel: y, contacts: [], deviceId: 1, status: .init(isCutOff: true, canBridge: false))
            link.start()
            x.write(NearbyHandshake(isInitiator: true).hello + NearbyHandshake.randomBytes(size))
            // The shortest just looks unfinished, so it isn't closed yet.
            try? await Task.sleep(for: .milliseconds(100))
            #expect(!link.isReady)
        }
    }

    /// Two contacts who both have no signal find each other twice.
    @Test func twoLinksToTheSamePersonBecomeOne() async {
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: true)
        let b = Phone(air, contacts: [bob.contact(ann)], cutOff: true)
        air.meet()
        #expect(await eventually { !a.linked.isEmpty && !b.linked.isEmpty })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(a.engine.linkedContacts == ["bob"] && b.engine.linkedContacts == ["ann"])
        #expect(await a.engine.send(envelope: Data([1]), to: "bob"))
        #expect(await b.engine.send(envelope: Data([2]), to: "ann"))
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

// MARK: - Bridging

@MainActor
struct BridgeTests {
    private func pair(limits: BridgeLimiter.Limits = .init(), timing: NearbyLink.Timing = .init()) async -> (cutOff: Phone, helper: Phone) {
        let air = Air()
        let a = Phone(air, cutOff: true, timing: timing)
        let b = Phone(air, cutOff: false, limits: limits, timing: timing)
        air.meet()
        _ = await eventually { a.engine.canCarry && b.engine.isHelping }
        return (a, b)
    }

    @Test func strangerCarriesARequestUnchanged() async throws {
        let (a, b) = await pair()
        let answer = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        b.relay = { _ in answer }
        let request = try sealedRequest()
        #expect(try await a.engine.carry(request) == answer)
        #expect(b.forwarded == [request])
        #expect(b.savedUse?.bytes == request.count + answer.count)
        // They stay strangers.
        #expect(a.engine.linkedContacts.isEmpty && b.engine.linkedContacts.isEmpty)
    }

    /// Only something sealed to the relay is passed on.
    @Test func otherTrafficIsRefused() async throws {
        let (a, b) = await pair()
        b.relay = { $0 }
        for junk in [Data("GET / HTTP/1.1".utf8), Data(count: 2000), try sealedRequest().dropLast(1)] {
            await #expect(throws: (any Error).self) { try await a.engine.carry(Data(junk)) }
        }
        #expect(b.forwarded.isEmpty)
    }

    @Test func helperRefusesOnceTheDayIsUsedUp() async throws {
        var limits = BridgeLimiter.Limits()
        let request = try sealedRequest()
        limits.bytesPerDay = request.count + 100
        let (a, b) = await pair(limits: limits)
        b.relay = { _ in Data(count: 200) }
        _ = try await a.engine.carry(request)
        await #expect(throws: (any Error).self) { try await a.engine.carry(request) }
        #expect(b.forwarded.count == 1)
        b.engine.tick()
        #expect(await eventually { !a.engine.canCarry })
    }

    @Test func helperStopsWhenItLosesSignalOrOptsOut() async {
        let (a, b) = await pair()
        b.engine.reachabilityChanged(isCutOff: true, hasServer: false)
        #expect(await eventually { !a.engine.canCarry })
        let (c, d) = await pair()
        d.engine.settings.helpsOthers = false
        #expect(await eventually { !c.engine.canCarry })
        let (e, f) = await pair()
        f.engine.settings.isSaving = true
        #expect(await eventually { !e.engine.canCarry })
    }

    @Test func relayFailureIsAFailure() async throws {
        let (a, b) = await pair()
        let request = try sealedRequest()
        await #expect(throws: (any Error).self) { try await a.engine.carry(request) }
        #expect(b.forwarded.count == 1)
    }

    /// A text goes ahead of a long answer already on its way.
    @Test func textsOvertakeBridgeTraffic() async throws {
        let ann = Person(name: "ann"), bob = Person(name: "bob")
        let air = Air()
        let a = Phone(air, contacts: [ann.contact(bob)], cutOff: true)
        let b = Phone(air, contacts: [bob.contact(ann)], cutOff: false)
        b.relay = { _ in
            // Only the start of the answer gets out before the text is sent.
            for channel in air.channels { channel.isHeld = true }
            return Data(count: 120_000)
        }
        air.meet()
        #expect(await eventually { !a.linked.isEmpty && !b.linked.isEmpty && a.engine.canCarry })
        var answered = false
        let carried = Task { @MainActor in
            let answer = try? await a.engine.carry(sealedRequest())
            answered = true
            return answer?.count
        }
        #expect(await eventually { !b.forwarded.isEmpty })
        var overtook = false
        a.whenReceived = { overtook = !answered }
        let sent = Task { @MainActor in await b.engine.send(envelope: Data([1]), to: "ann") }
        try await Task.sleep(for: .milliseconds(50))
        for channel in air.channels { channel.isHeld = false }
        #expect(await sent.value)
        #expect(overtook)
        #expect(await carried.value == 120_000)
    }
}

struct BridgeLimiterTests {
    @Test func limitsRatePerLinkAndOverall() throws {
        let request = try sealedRequest(), now = Date(timeIntervalSince1970: 1_800_000_000)
        var limiter = BridgeLimiter(now: now)
        let one = UUID()
        for _ in 0..<20 {
            #expect(limiter.begin(link: one, request: request, now: now) == nil)
            limiter.finish(link: one, answerBytes: 0, now: now)
        }
        #expect(limiter.begin(link: one, request: request, now: now) == .tooBusy)
        // Reconnecting as someone new gets a fresh link allowance, not a fresh
        // overall one.
        var served = 0
        for _ in 0..<100 {
            let link = UUID()
            if limiter.begin(link: link, request: request, now: now) == nil { served += 1; limiter.finish(link: link, answerBytes: 0, now: now) }
        }
        #expect(served <= 20)
        #expect(limiter.begin(link: one, request: request, now: now.addingTimeInterval(60)) == nil)
    }

    @Test func limitsRequestsAtOnce() throws {
        let request = try sealedRequest(), now = Date()
        var limiter = BridgeLimiter(now: now)
        let a = UUID(), b = UUID(), c = UUID()
        #expect(limiter.begin(link: a, request: request, now: now) == nil)
        #expect(limiter.begin(link: a, request: request, now: now) == nil)
        #expect(limiter.begin(link: a, request: request, now: now) == .tooBusy)
        #expect(limiter.begin(link: b, request: request, now: now) == nil)
        #expect(limiter.begin(link: b, request: request, now: now) == nil)
        #expect(limiter.begin(link: c, request: request, now: now) == .tooBusy)
    }

    @Test func dayResetsButNotBackwards() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day = Int(now.timeIntervalSince1970 / 86_400)
        var limiter = BridgeLimiter(today: .init(day: day, bytes: 10 << 20), now: now)
        let before = limiter.hasRoom(now: now.addingTimeInterval(-86_400))
        #expect(!before)
        let same = limiter.hasRoom(now: now)
        #expect(!same)
        let after = limiter.hasRoom(now: now.addingTimeInterval(86_400))
        #expect(after)
    }

    @Test func requestShape() throws {
        let max = BridgeRequest.maxPlaintext
        for size in [0, 100, 5000, 60_000] { #expect(RelayTunnel.isSealedRequest(try sealedRequest(size), maxPlaintext: max)) }
        #expect(!RelayTunnel.isSealedRequest(try sealedRequest(70_000), maxPlaintext: max))
        #expect(!RelayTunnel.isSealedRequest(Data(), maxPlaintext: max))
    }

    @Test func onlyMessagingAsksForHelp() {
        func ok(_ method: String, _ path: String, _ size: Int = 0) -> Bool {
            BridgeRequest.isEligible(method: method, path: path, bodySize: size)
        }
        #expect(ok("POST", "/v1/messages/sealed", 4000) && ok("GET", "/v1/queue") && ok("POST", "/v1/messages/ack"))
        #expect(ok("GET", "/v1/keys/abc/sealed") && ok("POST", "/v1/send-tokens") && ok("GET", "/v1/certificate/delivery"))
        #expect(!ok("PUT", "/v1/attachments/abc") && !ok("GET", "/v1/devices") && !ok("DELETE", "/v1/accounts"))
        #expect(!ok("PUT", "/v1/keys/abc") && !ok("GET", "/v1/keys/abc/other") && !ok("POST", "/v1/messages/sealed", 70_000))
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
