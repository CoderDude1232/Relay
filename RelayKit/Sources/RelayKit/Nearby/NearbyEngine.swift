//
//  NearbyEngine.swift
//  RelayKit
//
//  Runs Bluetooth messaging (docs/NEARBY.md): when to look for nearby phones,
//  which links to keep, sending to a contact directly, and passing requests to
//  the relay for a phone with no signal, or having one pass ours on.
//
//  Only while Relay is on screen. It knows nothing about messages: the app
//  gives it sealed envelopes and sealed relay requests.
//

import Foundation

@MainActor
public protocol NearbyEngineDelegate: AnyObject {
    /// People this phone would talk to over Bluetooth, most recent first.
    func nearbyContacts() -> [NearbyContact]
    /// An envelope from a contact's phone. True once it's safely stored.
    func nearbyReceived(envelope: Data, from contact: String) async -> Bool
    /// A contact's phone is linked and ready for messages.
    func nearbyLinked(contact: String)
    /// Posts a sealed request to the relay for another phone, unchanged.
    func nearbyForward(_ request: Data) async throws -> Data
    /// Who's linked, or whether a nearby phone will carry requests, changed.
    func nearbyChanged()
    /// The day's bridging use changed; save it.
    func nearbyBridged(_ use: BridgeLimiter.DayUse)
}

@MainActor
public final class NearbyEngine {
    public struct Settings: Sendable, Equatable {
        public var isOn = true
        /// Pass on requests for nearby phones with no signal.
        public var helpsOthers = true
        /// Low Data Mode or Low Power Mode: no helping for now.
        public var isSaving = false
        public init() {}
    }

    /// At most this many phones at once, helped or not.
    static let maxLinks = 4
    /// A phone with a connection scans for the first part of each round.
    static let scanRound: TimeInterval = 20
    static let scanFor: TimeInterval = 5
    /// How long to leave a phone alone after finding nothing to do with it.
    static let ignoreFor: TimeInterval = 180
    /// A link nobody needs any more closes after this.
    static let idleClose: TimeInterval = 20

    public weak var delegate: (any NearbyEngineDelegate)?
    private let radio: any NearbyRadio
    private let deviceId: UInt32
    private let timing: NearbyLink.Timing

    public var settings = Settings() { didSet { if settings != oldValue { update() } } }
    /// Looks all the time, not in short bursts: a chat with an undelivered
    /// text is open.
    public var isEager = false { didSet { if isEager != oldValue { update() } } }
    /// Something is waiting to go to or come from someone nearby.
    public var hasWork: ((String) -> Bool)?

    public private(set) var isRunning = false
    private var isCutOff = false
    private var hasServer = true
    private var limiter: BridgeLimiter
    private var links: [NearbyLink] = []
    /// Links whose contact the delegate knows about.
    private var announced: Set<UUID> = []
    private var ignoredUntil: [UUID: Date] = [:]
    private var startedAt = Date()
    private var lastSnapshot = Snapshot()

    private struct Snapshot: Equatable {
        var contacts: Set<String> = []
        var canCarry = false
        var isHelping = false
        var availability = NearbyAvailability.unknown
    }

    public init(radio: any NearbyRadio, deviceId: UInt32, limiter: BridgeLimiter = BridgeLimiter()) {
        self.radio = radio
        self.deviceId = deviceId
        self.limiter = limiter
        timing = NearbyLink.Timing()
        connectRadio()
    }

    init(radio: any NearbyRadio, deviceId: UInt32, limiter: BridgeLimiter, timing: NearbyLink.Timing) {
        self.radio = radio
        self.deviceId = deviceId
        self.limiter = limiter
        self.timing = timing
        connectRadio()
    }

    private func connectRadio() {
        radio.onChannel = { [weak self] in self?.opened($0) }
        radio.shouldConnect = { [weak self] in self?.shouldConnect($0) ?? false }
        radio.onAvailabilityChange = { [weak self] in self?.update() }
    }

    // MARK: State

    public var availability: NearbyAvailability { isRunning ? radio.availability : .unknown }
    /// Contacts whose phones are linked now.
    public var linkedContacts: Set<String> { Set(links.compactMap { $0.remoteDevice == nil || !$0.isReady ? nil : $0.contact?.id }) }
    /// A nearby phone will pass requests on to the relay.
    public var canCarry: Bool { links.contains { $0.isReady && $0.remoteStatus.canBridge } }
    /// This phone is ready to pass requests on for another right now.
    public var isHelping: Bool { links.contains { $0.isReady && $0.remoteStatus.isCutOff && $0.status.canBridge } }

    public func remoteDevice(of contact: String) -> UInt32? { link(to: contact)?.remoteDevice }

    private func link(to contact: String) -> NearbyLink? {
        links.first { $0.isReady && $0.remoteDevice != nil && $0.contact?.id == contact }
    }

    public func start(now: Date = Date()) {
        guard !isRunning else { return }
        isRunning = true
        startedAt = now
        update(now: now)
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        for link in links { link.close() }
        links = []
        ignoredUntil = [:]
        radio.stop()
        notifyIfChanged()
    }

    /// Whether this phone is cut off (see ServerReachability), and whether the
    /// relay is answering right now.
    public func reachabilityChanged(isCutOff: Bool, hasServer: Bool) {
        guard isCutOff != self.isCutOff || hasServer != self.hasServer else { return }
        self.isCutOff = isCutOff
        self.hasServer = hasServer
        // Whatever was no use before may be now.
        ignoredUntil = [:]
        update()
    }

    /// Someone was blocked, or a chat hidden: drop links that are no longer
    /// allowed.
    public func contactsChanged() {
        guard links.contains(where: { $0.contact != nil }) else { return }
        let allowed = Set((delegate?.nearbyContacts() ?? []).map(\.id))
        for link in links where link.contact.map({ !allowed.contains($0.id) }) ?? false { link.close() }
    }

    private func canBridge(_ now: Date) -> Bool {
        settings.helpsOthers && !settings.isSaving && hasServer && !isCutOff && limiter.hasRoom(now: now)
    }

    /// Call about once a second while running.
    public func tick(now: Date = Date()) {
        guard isRunning else { return }
        for link in links { link.tick(now: now) }
        for link in links where link.isReady && now.timeIntervalSince(link.lastUsed) > Self.idleClose && !isUseful(link) {
            ignore(link, now: now)
            link.close()
        }
        ignoredUntil = ignoredUntil.filter { $0.value > now }
        update(now: now)
    }

    private func update(now: Date = Date()) {
        let status = NearbyStatus(isCutOff: isCutOff, canBridge: canBridge(now))
        for link in links { link.status = status }
        let active = isRunning && settings.isOn
        if !active { for link in links { link.close() } }
        let hasRoom = links.count < Self.maxLinks
        radio.setAdvertising(active && isCutOff && hasRoom)
        let inWindow = now.timeIntervalSince(startedAt).truncatingRemainder(dividingBy: Self.scanRound) < Self.scanFor
        radio.setScanning(active && hasRoom && (isCutOff || isEager || inWindow))
        notifyIfChanged()
    }

    private func notifyIfChanged() {
        let snapshot = Snapshot(contacts: linkedContacts, canCarry: canCarry, isHelping: isHelping, availability: availability)
        guard snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        delegate?.nearbyChanged()
    }

    // MARK: Links

    private func shouldConnect(_ peripheral: UUID) -> Bool {
        guard isRunning, settings.isOn, links.count < Self.maxLinks else { return false }
        if links.contains(where: { $0.channel.peripheralId == peripheral }) { return false }
        return (ignoredUntil[peripheral] ?? .distantPast) <= Date()
    }

    private func ignore(_ link: NearbyLink, now: Date = Date()) {
        if let id = link.channel.peripheralId { ignoredUntil[id] = now.addingTimeInterval(Self.ignoreFor) }
    }

    private func isUseful(_ link: NearbyLink) -> Bool {
        // One of the two has no signal and the other can do something about it.
        if link.contact != nil { return isCutOff || link.remoteStatus.isCutOff || (hasWork?(link.contact!.id) ?? false) }
        return (isCutOff && link.remoteStatus.canBridge) || (link.remoteStatus.isCutOff && link.status.canBridge)
    }

    private func opened(_ channel: any NearbyChannel) {
        guard isRunning, settings.isOn, links.count < Self.maxLinks, let delegate else { return channel.close() }
        let link = NearbyLink(channel: channel, contacts: delegate.nearbyContacts(), deviceId: deviceId,
                              status: NearbyStatus(isCutOff: isCutOff, canBridge: canBridge(Date())), timing: timing)
        links.append(link)
        link.onReady = { [weak self, weak link] in link.map { self?.ready($0) } }
        link.onStatus = { [weak self, weak link] in
            guard let self, let link else { return }
            self.notifyIfChanged()
            if let contact = link.contact?.id, link.remoteDevice != nil, !self.announced.contains(link.id) {
                self.announced.insert(link.id)
                self.delegate?.nearbyLinked(contact: contact)
            }
        }
        link.onClose = { [weak self, weak link] in link.map { self?.closed($0) } }
        link.onEnvelope = { [weak self, weak link] envelope in
            guard let contact = link?.contact?.id, let delegate = self?.delegate else { return false }
            return await delegate.nearbyReceived(envelope: envelope, from: contact)
        }
        link.onBridge = { [weak self, weak link] request in
            guard let self, let link else { return .refused }
            return await self.forward(request, for: link)
        }
        link.start()
    }

    private func ready(_ link: NearbyLink) {
        if let contact = link.contact?.id,
           let other = links.first(where: { $0 !== link && $0.isReady && $0.contact?.id == contact }) {
            // Both phones connected to each other: both keep the same one.
            let drop = link.tieBreaker.lexicographicallyPrecedes(other.tieBreaker) ? other : link
            drop.close()
            if drop === link { return }
            return notifyIfChanged()
        }
        guard isUseful(link) else {
            ignore(link)
            return link.close()
        }
        // A contact is announced once they've said which device they are.
        notifyIfChanged()
    }

    private func closed(_ link: NearbyLink) {
        limiter.forget(link: link.id)
        announced.remove(link.id)
        // Never got as far as saying hello: leave it alone for a while.
        if link.contact == nil, Date().timeIntervalSince(link.openedAt) < 15, !link.wasReady { ignore(link) }
        links.removeAll { $0 === link }
        notifyIfChanged()
    }

    // MARK: Messages

    /// Sends a sealed envelope straight to a contact's phone. True once stored.
    public func send(envelope: Data, to contact: String) async -> Bool {
        guard let link = link(to: contact) else { return false }
        return await link.send(envelope: envelope)
    }

    // MARK: Bridging

    /// Passes a request on for the phone at the other end of `link`.
    private func forward(_ request: Data, for link: NearbyLink) async -> BridgeAnswer {
        guard canBridge(Date()), let delegate else { return .refused }
        guard limiter.begin(link: link.id, request: request) == nil else { return .refused }
        var received = 0
        defer {
            limiter.finish(link: link.id, answerBytes: received)
            delegate.nearbyBridged(limiter.today)
        }
        do {
            let answer = try await delegate.nearbyForward(request)
            received = answer.count
            return answer.count <= BridgeRequest.maxAnswer ? .ok(answer) : .tooLarge
        } catch {
            return .failed
        }
    }

    /// Has a nearby phone pass one of our sealed requests to the relay. Tries
    /// another only if the first never sent it.
    public func carry(_ request: Data) async throws -> Data {
        guard request.count <= RelayTunnel.sealedRequestOverhead + BridgeRequest.maxPlaintext else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        for link in links where link.isReady && link.remoteStatus.canBridge {
            switch await link.bridge(request) {
            case .ok(let answer): return answer
            case .refused: continue
            case .tooLarge: throw URLError(.dataLengthExceedsMaximum)
            case .failed: throw URLError(.networkConnectionLost)
            }
        }
        throw URLError(.notConnectedToInternet)
    }
}
