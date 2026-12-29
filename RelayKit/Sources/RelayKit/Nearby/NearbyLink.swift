//
//  NearbyLink.swift
//  RelayKit
//
//  One encrypted Bluetooth link: the handshake (NearbyCrypto), then small
//  numbered messages in both directions, cut into fragments.
//

import Foundation

/// What a phone tells the other end about itself.
struct NearbyStatus: Equatable, Sendable {
    /// No connection to the relay.
    var isCutOff: Bool

    var byte: UInt8 { isCutOff ? 1 : 0 }
    init(isCutOff: Bool) { self.isCutOff = isCutOff }
    /// Other bits are for later versions.
    init(byte: UInt8) { self.init(isCutOff: byte & 1 != 0) }
}

@MainActor
final class NearbyLink {
    enum Kind: UInt8 {
        case offer = 1, answer, status, device
        case envelope = 16, stored, notStored
        case ping = 64

        /// Largest whole message accepted.
        var limit: Int {
            switch self {
            case .offer: 1 + NearbyHandshake.tagCount * NearbyHandshake.tagLength
            case .answer: 1 + NearbyHandshake.tagLength
            case .status, .device, .stored, .notStored, .ping: 16
            case .envelope: NearbyLink.maxEnvelope
            }
        }
    }

    struct Timing: Sendable {
        var handshake: Duration = .seconds(10)
        var envelope: Duration = .seconds(8)
        var pingEvery: TimeInterval = 10
        var deadAfter: TimeInterval = 25
        init() {}
    }

    nonisolated static let maxEnvelope = 16 << 10
    /// Plaintext per fragment, after its 6-byte header.
    nonisolated static let fragmentSize = 1024
    private static let fragmentHeader = 6
    /// Bytes handed to the radio before waiting for it to catch up.
    private static let highWater = 4096

    let id = UUID()
    let channel: any NearbyChannel
    let openedAt = Date()
    private let contacts: [NearbyContact]
    private let timing: Timing
    private let deviceId: UInt32
    private var handshake: NearbyHandshake?
    private var keys: NearbyKeys?
    private var input = Data()
    private var receivedBytes = 0

    private(set) var isReady = false
    private(set) var isClosed = false
    private(set) var wasReady = false
    /// The contact at the other end, once each has proved who they are.
    private(set) var contact: NearbyContact?
    /// Their Relay device, told only to a contact.
    private(set) var remoteDevice: UInt32?
    private(set) var remoteStatus = NearbyStatus(isCutOff: false)
    private(set) var lastUsed = Date()
    private var lastReceived = Date()
    private var lastSent = Date()

    var status: NearbyStatus {
        didSet { if status != oldValue, isReady { enqueue(.status, 0, Data([status.byte])) } }
    }

    var onReady: (() -> Void)?
    /// Why things happened, for the debug log. Never who or what.
    var log: ((String) -> Void)?
    var onStatus: (() -> Void)?
    var onClose: (() -> Void)?
    /// An envelope from the contact; true once it's safely stored.
    var onEnvelope: ((Data) async -> Bool)?

    init(channel: any NearbyChannel, contacts: [NearbyContact], deviceId: UInt32, status: NearbyStatus, timing: Timing = Timing()) {
        self.channel = channel
        self.contacts = contacts
        self.deviceId = deviceId
        self.status = status
        self.timing = timing
    }

    func start() {
        let handshake = NearbyHandshake(isInitiator: channel.isInitiator)
        self.handshake = handshake
        channel.onDrained = { [weak self] in self?.pump() }
        channel.onClose = { [weak self] in
            self?.log?("the other phone or iOS ended it")
            self?.finishClosing()
        }
        channel.write(handshake.hello)
        // After our hello: their first bytes may be here already, and the
        // answer to them must not go out before it.
        channel.onReceive = { [weak self] in self?.received($0) }
        let limit = timing.handshake
        Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard let self, !self.isReady, !self.isClosed else { return }
            self.log?("handshake timed out, \(self.keys == nil ? "no hello" : "no answer") from the other phone; \(self.receivedBytes) bytes in, \(self.channel.queuedBytes) still to go out")
            self.close()
        }
    }

    func close() {
        guard !isClosed else { return }
        channel.close()
        finishClosing()
    }

    private func finishClosing() {
        guard !isClosed else { return }
        isClosed = true
        isReady = false
        channel.onReceive = nil
        channel.onDrained = nil
        channel.onClose = nil
        outbox = []
        let waiting = envelopesWaiting.values
        envelopesWaiting = [:]
        for w in waiting { w.resume(returning: false) }
        onClose?()
    }

    /// Keeps an idle link alive and drops a dead one. Call about once a second.
    func tick(now: Date = Date()) {
        guard isReady else { return }
        if now.timeIntervalSince(lastReceived) > timing.deadAfter {
            log?("nothing heard for a while")
            return close()
        }
        if now.timeIntervalSince(lastSent) > timing.pingEvery { enqueue(.ping, 0, Data()) }
    }

    // MARK: Requests

    private var nextId: UInt32 = 1
    private var envelopesWaiting: [UInt32: CheckedContinuation<Bool, Never>] = [:]

    private func takeId() -> UInt32 {
        defer { nextId &+= 1 }
        return nextId
    }

    /// Sends an end-to-end encrypted envelope to the contact. True once their
    /// phone has stored it; false doesn't mean it didn't arrive.
    func send(envelope: Data) async -> Bool {
        guard isReady, contact != nil, envelope.count <= Self.maxEnvelope else { return false }
        lastUsed = Date()
        let id = takeId()
        let limit = timing.envelope
        return await withCheckedContinuation { continuation in
            envelopesWaiting[id] = continuation
            enqueue(.envelope, id, envelope)
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.envelopesWaiting.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    // MARK: Sending

    private struct Outgoing {
        let kind: Kind
        let id: UInt32
        let body: Data
        var offset = 0
    }
    private var outbox: [Outgoing] = []

    private func enqueue(_ kind: Kind, _ id: UInt32, _ body: Data) {
        guard !isClosed else { return }
        outbox.append(Outgoing(kind: kind, id: id, body: body))
        pump()
    }

    /// The radio may ask for more while it's being given some.
    private var isPumping = false

    private func pump() {
        guard !isPumping else { return }
        isPumping = true
        defer { isPumping = false }
        while !isClosed, channel.queuedBytes < Self.highWater {
            guard !outbox.isEmpty else { return }
            if writeFragment(&outbox[0]) { outbox.removeFirst() }
        }
    }

    /// Writes the next piece; true when that was the last.
    private func writeFragment(_ message: inout Outgoing) -> Bool {
        let end = min(message.offset + Self.fragmentSize, message.body.count)
        let isLast = end == message.body.count
        var plain = Data([message.kind.rawValue, isLast ? 1 : 0])
        withUnsafeBytes(of: message.id.bigEndian) { plain.append(contentsOf: $0) }
        plain.append(message.body[message.body.startIndex + message.offset..<message.body.startIndex + end])
        message.offset = end
        guard let sealed = try? keys?.seal(plain) else { return true }
        var frame = Data()
        withUnsafeBytes(of: UInt16(sealed.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(sealed)
        lastSent = Date()
        channel.write(frame)
        return isLast
    }

    // MARK: Receiving

    private struct Partial { var id: UInt32; var body: Data }
    /// At most one message of each kind is in pieces at a time, since a sender
    /// finishes one before starting the next.
    private var partials: [Kind: Partial] = [:]

    private func received(_ data: Data) {
        guard !isClosed else { return }
        input.append(data)
        receivedBytes += data.count
        do {
            if keys == nil {
                guard input.count >= NearbyHandshake.helloLength else { return }
                guard let handshake else { throw NearbyError.malformed }
                keys = try handshake.finish(theirHello: Data(input.prefix(NearbyHandshake.helloLength)))
                self.handshake = nil
                input = Data(input.dropFirst(NearbyHandshake.helloLength))
                if channel.isInitiator, let keys {
                    enqueue(.offer, 0, Data([status.byte]) + NearbyHandshake.offer(contacts, transcript: keys.transcript))
                }
            }
            while !isClosed, input.count >= 2 {
                let length = Int(input[input.startIndex]) << 8 | Int(input[input.startIndex + 1])
                guard length >= NearbyKeys.overhead + Self.fragmentHeader,
                      length <= NearbyKeys.overhead + Self.fragmentHeader + Self.fragmentSize
                else { throw NearbyError.malformed }
                guard input.count >= 2 + length else { return }
                let sealed = Data(input.dropFirst(2).prefix(length))
                input = Data(input.dropFirst(2 + length))
                guard let plain = try keys?.open(sealed) else { throw NearbyError.malformed }
                lastReceived = Date()
                try fragment(plain)
            }
        } catch {
            log?("bytes that make no sense \(isReady ? "after" : "during") the handshake: \(type(of: error))")
            close()
        }
    }

    private func fragment(_ plain: Data) throws {
        guard let kind = Kind(rawValue: plain[plain.startIndex]) else { return } // from a newer version
        // Before the handshake is over only its own messages may come.
        let isHandshake = kind == .offer || kind == .answer
        guard isReady != isHandshake else { throw NearbyError.malformed }
        let isLast = plain[plain.startIndex + 1] == 1
        let id = plain.dropFirst(2).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let body = plain.dropFirst(Self.fragmentHeader)
        var partial = partials.removeValue(forKey: kind) ?? Partial(id: id, body: Data())
        guard partial.id == id, partial.body.count + body.count <= kind.limit, isLast || !body.isEmpty else { throw NearbyError.malformed }
        partial.body.append(body)
        guard isLast else { return partials[kind] = partial }
        try handle(kind, id, partial.body)
    }

    private func handle(_ kind: Kind, _ id: UInt32, _ body: Data) throws {
        switch kind {
        case .offer:
            guard !channel.isInitiator, let keys, body.count == kind.limit else { throw NearbyError.malformed }
            remoteStatus = NearbyStatus(byte: body[body.startIndex])
            let match = NearbyHandshake.recognise(offer: body.dropFirst(), contacts: contacts, transcript: keys.transcript)
            enqueue(.answer, 0, Data([status.byte]) + NearbyHandshake.answer(to: match, transcript: keys.transcript))
            // Sealed synchronously only if the radio had room; the keys may
            // not change until it's written.
            isPumping = true
            while !outbox.isEmpty { if writeFragment(&outbox[0]) { outbox.removeFirst() } }
            isPumping = false
            ready(match)
        case .answer:
            guard channel.isInitiator, let keys, body.count == kind.limit else { throw NearbyError.malformed }
            remoteStatus = NearbyStatus(byte: body[body.startIndex])
            ready(NearbyHandshake.recognise(answer: body.dropFirst(), contacts: contacts, transcript: keys.transcript))
        case .status:
            guard let byte = body.first else { throw NearbyError.malformed }
            remoteStatus = NearbyStatus(byte: byte)
            onStatus?()
        case .device:
            guard contact != nil, body.count == 4 else { return }
            remoteDevice = body.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            onStatus?()
        case .envelope:
            guard contact != nil, let onEnvelope else { return enqueue(.notStored, id, Data()) }
            lastUsed = Date()
            Task { [weak self] in
                let stored = await onEnvelope(body)
                self?.enqueue(stored ? .stored : .notStored, id, Data())
            }
        case .stored, .notStored:
            envelopesWaiting.removeValue(forKey: id)?.resume(returning: kind == .stored)
        case .ping: break
        }
    }

    private func ready(_ match: NearbyContact?) {
        contact = match
        if let match { keys = keys?.bound(to: match) }
        isReady = true
        wasReady = true
        if match != nil {
            var device = Data()
            withUnsafeBytes(of: deviceId.bigEndian) { device.append(contentsOf: $0) }
            enqueue(.device, 0, device)
        }
        onReady?()
    }
}
