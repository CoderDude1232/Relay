//
//  NearbyLink.swift
//  RelayKit
//
//  One encrypted Bluetooth link: the handshake (NearbyCrypto), then small
//  numbered messages in both directions. Messages are cut into fragments so a
//  text can overtake a long relay answer already on its way.
//

import Foundation

/// What a phone tells the other end about itself.
struct NearbyStatus: Equatable, Sendable {
    /// No connection to the relay.
    var isCutOff: Bool
    /// Will pass on requests to the relay.
    var canBridge: Bool

    var byte: UInt8 { (isCutOff ? 1 : 0) | (canBridge ? 2 : 0) }
    init(isCutOff: Bool, canBridge: Bool) {
        self.isCutOff = isCutOff
        self.canBridge = canBridge
    }
    init(byte: UInt8) { self.init(isCutOff: byte & 1 != 0, canBridge: byte & 2 != 0) }
}

enum BridgeAnswer: Sendable, Equatable {
    case ok(Data)
    /// The helper has done enough for now, or lost its own connection. The
    /// request never left it, so another helper may be asked.
    case refused
    /// The helper sent it and something went wrong; it may have arrived.
    case failed
    case tooLarge
}

@MainActor
final class NearbyLink {
    enum Kind: UInt8 {
        case offer = 1, answer, status, device
        case envelope = 16, stored, notStored
        case bridge = 32, bridged, bridgeRefused, bridgeFailed, bridgeTooLarge
        case ping = 64

        /// Largest whole message accepted.
        var limit: Int {
            switch self {
            case .offer: 1 + NearbyHandshake.tagCount * NearbyHandshake.tagLength
            case .answer: 1 + NearbyHandshake.tagLength
            case .status, .device, .stored, .notStored, .bridgeRefused, .bridgeFailed, .bridgeTooLarge, .ping: 16
            case .envelope: NearbyLink.maxEnvelope
            case .bridge: RelayTunnel.sealedRequestOverhead + BridgeRequest.maxPlaintext
            case .bridged: BridgeRequest.maxAnswer
            }
        }
    }

    struct Timing: Sendable {
        var handshake: Duration = .seconds(10)
        var envelope: Duration = .seconds(8)
        var bridge: Duration = .seconds(30)
        var pingEvery: TimeInterval = 10
        var deadAfter: TimeInterval = 25
        init() {}
    }

    nonisolated static let maxEnvelope = 16 << 10
    /// Plaintext per fragment, after its 6-byte header.
    nonisolated static let fragmentSize = 1024
    private static let fragmentHeader = 6
    /// Bytes handed to the radio before waiting, so urgent messages aren't
    /// stuck behind a long one.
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

    private(set) var isReady = false
    private(set) var isClosed = false
    private(set) var wasReady = false
    /// The contact at the other end, once each has proved who they are.
    private(set) var contact: NearbyContact?
    /// Their Relay device, told only to a contact.
    private(set) var remoteDevice: UInt32?
    private(set) var remoteStatus = NearbyStatus(isCutOff: false, canBridge: false)
    private(set) var lastUsed = Date()
    private var lastReceived = Date()
    private var lastSent = Date()

    var status: NearbyStatus {
        didSet { if status != oldValue, isReady { enqueue(.status, 0, Data([status.byte]), urgent: true) } }
    }

    var onReady: (() -> Void)?
    var onStatus: (() -> Void)?
    var onClose: (() -> Void)?
    /// An envelope from the contact; true once it's safely stored.
    var onEnvelope: ((Data) async -> Bool)?
    var onBridge: ((Data) async -> BridgeAnswer)?

    /// The same on both phones, to agree on which of two links to keep.
    var tieBreaker: Data { keys?.transcript ?? Data() }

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
        channel.onReceive = { [weak self] in self?.received($0) }
        channel.onDrained = { [weak self] in self?.pump() }
        channel.onClose = { [weak self] in self?.finishClosing() }
        channel.write(handshake.hello)
        let limit = timing.handshake
        Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard let self, !self.isReady else { return }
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
        urgent = []
        bulk = []
        let waiting = envelopesWaiting.values
        envelopesWaiting = [:]
        for w in waiting { w.resume(returning: false) }
        let carried = bridgesWaiting.values
        bridgesWaiting = [:]
        for w in carried { w.resume(returning: .failed) }
        onClose?()
    }

    /// Keeps an idle link alive and drops a dead one. Call about once a second.
    func tick(now: Date = Date()) {
        guard isReady else { return }
        if now.timeIntervalSince(lastReceived) > timing.deadAfter { return close() }
        if now.timeIntervalSince(lastSent) > timing.pingEvery { enqueue(.ping, 0, Data(), urgent: true) }
    }

    // MARK: Requests

    private var nextId: UInt32 = 1
    private var envelopesWaiting: [UInt32: CheckedContinuation<Bool, Never>] = [:]
    private var bridgesWaiting: [UInt32: CheckedContinuation<BridgeAnswer, Never>] = [:]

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
            enqueue(.envelope, id, envelope, urgent: true)
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.envelopesWaiting.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    /// Asks the other phone to pass a sealed request on to the relay.
    func bridge(_ request: Data) async -> BridgeAnswer {
        guard isReady, remoteStatus.canBridge, request.count <= Kind.bridge.limit else { return .refused }
        lastUsed = Date()
        let id = takeId()
        let limit = timing.bridge
        return await withCheckedContinuation { continuation in
            bridgesWaiting[id] = continuation
            enqueue(.bridge, id, request, urgent: false)
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.bridgesWaiting.removeValue(forKey: id)?.resume(returning: .failed)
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
    private var urgent: [Outgoing] = []
    private var bulk: [Outgoing] = []

    private func enqueue(_ kind: Kind, _ id: UInt32, _ body: Data, urgent isUrgent: Bool) {
        guard !isClosed else { return }
        if isUrgent { urgent.append(Outgoing(kind: kind, id: id, body: body)) } else { bulk.append(Outgoing(kind: kind, id: id, body: body)) }
        pump()
    }

    /// The radio may ask for more while it's being given some.
    private var isPumping = false

    private func pump() {
        guard !isPumping else { return }
        isPumping = true
        defer { isPumping = false }
        while !isClosed, channel.queuedBytes < Self.highWater {
            if !urgent.isEmpty {
                if writeFragment(&urgent[0]) { urgent.removeFirst() }
            } else if !bulk.isEmpty {
                if writeFragment(&bulk[0]) { bulk.removeFirst() }
            } else {
                return
            }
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
    /// finishes one before starting the next of the same urgency.
    private var partials: [Kind: Partial] = [:]

    private func received(_ data: Data) {
        guard !isClosed else { return }
        input.append(data)
        do {
            if keys == nil {
                guard input.count >= NearbyHandshake.helloLength else { return }
                guard let handshake else { throw NearbyError.malformed }
                keys = try handshake.finish(theirHello: Data(input.prefix(NearbyHandshake.helloLength)))
                self.handshake = nil
                input = Data(input.dropFirst(NearbyHandshake.helloLength))
                if channel.isInitiator, let keys {
                    enqueue(.offer, 0, Data([status.byte]) + NearbyHandshake.offer(contacts, transcript: keys.transcript), urgent: true)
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
            enqueue(.answer, 0, Data([status.byte]) + NearbyHandshake.answer(to: match, transcript: keys.transcript), urgent: true)
            // Sealed synchronously only if the radio had room; the keys may
            // not change until it's written.
            isPumping = true
            while !urgent.isEmpty { if writeFragment(&urgent[0]) { urgent.removeFirst() } }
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
            guard contact != nil, let onEnvelope else { return enqueue(.notStored, id, Data(), urgent: true) }
            lastUsed = Date()
            Task { [weak self] in
                let stored = await onEnvelope(body)
                self?.enqueue(stored ? .stored : .notStored, id, Data(), urgent: true)
            }
        case .stored, .notStored:
            envelopesWaiting.removeValue(forKey: id)?.resume(returning: kind == .stored)
        case .bridge:
            guard let onBridge else { return enqueue(.bridgeRefused, id, Data(), urgent: true) }
            lastUsed = Date()
            Task { [weak self] in
                switch await onBridge(body) {
                case .ok(let answer) where answer.count <= BridgeRequest.maxAnswer: self?.enqueue(.bridged, id, answer, urgent: false)
                case .ok, .tooLarge: self?.enqueue(.bridgeTooLarge, id, Data(), urgent: true)
                case .refused: self?.enqueue(.bridgeRefused, id, Data(), urgent: true)
                case .failed: self?.enqueue(.bridgeFailed, id, Data(), urgent: true)
                }
            }
        case .bridged: bridgesWaiting.removeValue(forKey: id)?.resume(returning: .ok(body))
        case .bridgeRefused: bridgesWaiting.removeValue(forKey: id)?.resume(returning: .refused)
        case .bridgeFailed: bridgesWaiting.removeValue(forKey: id)?.resume(returning: .failed)
        case .bridgeTooLarge: bridgesWaiting.removeValue(forKey: id)?.resume(returning: .tooLarge)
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
            enqueue(.device, 0, device, urgent: true)
        }
        onReady?()
    }
}
