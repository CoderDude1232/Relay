//
//  NearbyEngine.swift
//  RelayKit
//
//  Runs Bluetooth messaging (docs/NEARBY.md): when to look for nearby phones,
//  which links to keep, and sending to a contact directly.
//
//  Only while Relay is on screen. It knows nothing about messages: the app
//  gives it sealed envelopes.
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
    /// Who's linked, or whether Bluetooth can be used, changed.
    func nearbyChanged()
}

@MainActor
public final class NearbyEngine {
    public struct Settings: Sendable, Equatable {
        public var isOn = true
        public init() {}
    }

    /// At most this many phones at once.
    static let maxLinks = 4
    /// A phone with a connection scans for the first part of each round.
    static let scanRound: TimeInterval = 20
    static let scanFor: TimeInterval = 5
    /// How long to leave a phone alone after finding nothing to do with it.
    static let ignoreFor: TimeInterval = 60
    /// After a connection that failed before the handshake was over, which is
    /// often just the radio.
    static let retryAfter: TimeInterval = 5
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
    /// For the debug log. Never who or what.
    public var log: ((String) -> Void)?

    public private(set) var isRunning = false
    private var isCutOff = false
    private var hasServer = true
    private var links: [NearbyLink] = []
    /// Links whose contact the delegate knows about.
    private var announced: Set<UUID> = []
    private var ignoredUntil: [UUID: Date] = [:]
    /// Short numbers for the debug log.
    private var names: [UUID: Int] = [:]
    private var nextName = 1
    private var startedAt = Date()
    private var lastSnapshot = Snapshot()

    private struct Snapshot: Equatable {
        var contacts: Set<String> = []
        var availability = NearbyAvailability.unknown
    }

    public init(radio: any NearbyRadio, deviceId: UInt32) {
        self.radio = radio
        self.deviceId = deviceId
        timing = NearbyLink.Timing()
        connectRadio()
    }

    init(radio: any NearbyRadio, deviceId: UInt32, timing: NearbyLink.Timing) {
        self.radio = radio
        self.deviceId = deviceId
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
        let status = NearbyStatus(isCutOff: isCutOff)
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
        let snapshot = Snapshot(contacts: linkedContacts, availability: availability)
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

    private func ignore(_ link: NearbyLink, for time: TimeInterval = NearbyEngine.ignoreFor, now: Date = Date()) {
        if let id = link.channel.peripheralId { ignoredUntil[id] = now.addingTimeInterval(time) }
    }

    private func isUseful(_ link: NearbyLink) -> Bool {
        // A contact, and one of the two has no signal.
        guard let contact = link.contact else { return false }
        return isCutOff || link.remoteStatus.isCutOff || (hasWork?(contact.id) ?? false)
    }

    private func opened(_ channel: any NearbyChannel) {
        guard isRunning, settings.isOn, links.count < Self.maxLinks, let delegate else { return channel.close() }
        let link = NearbyLink(channel: channel, contacts: delegate.nearbyContacts(), deviceId: deviceId,
                              status: NearbyStatus(isCutOff: isCutOff), timing: timing)
        links.append(link)
        let name = nextName
        nextName += 1
        names[link.id] = name
        log?("link \(name) open, \(channel.isInitiator ? "we" : "they") connected, \(delegate.nearbyContacts().count) people to look for")
        link.log = { [weak self] in self?.log?("link \(name): \($0)") }
        link.onReady = { [weak self, weak link] in link.map { self?.ready($0) } }
        link.onStatus = { [weak self, weak link] in
            guard let self, let link else { return }
            self.notifyIfChanged()
            if let contact = link.contact?.id, link.remoteDevice != nil, self.announced.insert(link.id).inserted {
                self.delegate?.nearbyLinked(contact: contact)
            }
        }
        link.onClose = { [weak self, weak link] in link.map { self?.closed($0) } }
        link.onEnvelope = { [weak self, weak link] envelope in
            guard let contact = link?.contact?.id, let delegate = self?.delegate else { return false }
            return await delegate.nearbyReceived(envelope: envelope, from: contact)
        }
        link.start()
    }

    private func ready(_ link: NearbyLink) {
        // If two phones have connected to each other, both links stay: ending
        // one can end the other, and either will do for sending.
        link.log?("handshake done, \(link.contact == nil ? "a stranger" : "a contact"), they are \(link.remoteStatus.isCutOff ? "cut off" : "online")")
        guard isUseful(link) else {
            ignore(link)
            return link.close()
        }
        // A contact is announced once they've said which device they are.
        notifyIfChanged()
    }

    private func closed(_ link: NearbyLink) {
        link.log?("closed")
        names[link.id] = nil
        announced.remove(link.id)
        if link.contact == nil, Date().timeIntervalSince(link.openedAt) < 15, !link.wasReady { ignore(link, for: Self.retryAfter) }
        links.removeAll { $0 === link }
        notifyIfChanged()
    }

    // MARK: Messages

    /// Sends a sealed envelope straight to a contact's phone. True once stored.
    public func send(envelope: Data, to contact: String) async -> Bool {
        guard let link = link(to: contact) else { return false }
        return await link.send(envelope: envelope)
    }
}
