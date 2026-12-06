//
//  OutboxFakes.swift
//  RelayCoreTests
//
//  In-memory stand-ins for the Outbox's seams: a relay with mailboxes and a
//  receiver behind each, peers' devices and sessions, stored messages, and
//  the kv table. "Encryption" passes the plaintext through.
//

import CryptoCore
import Foundation
import RelayKit
@testable import RelayCore

/// The relay, plus each device's receiver. The receiver drops a resend the
/// way EnvelopeProcessor does: same timestamp and text as one it stored.
@MainActor
final class FakeRelay: OutboxTransport {
    struct Delivery {
        let mailbox: String
        let device: DeviceAddress
        let content: Relay_Content_Content
        let policy: DeliveryPolicy
    }

    /// Mailboxes the relay currently serves. An unknown one gets a 403, like
    /// a rotated mailbox.
    var mailboxes: [String: DeviceAddress] = [:]
    /// Mailboxes whose sends fail with a dropped connection.
    var offline: Set<String> = []
    /// Drops the connection on this send attempt (1-based), once.
    var dropConnectionOnAttempt: Int?
    private(set) var attempts = 0
    private(set) var deliveries: [Delivery] = []

    func addDevice(_ account: String, _ deviceId: UInt32, mailbox: String) {
        mailboxes[mailbox] = DeviceAddress(account: account, deviceId: deviceId)
    }

    func sendSealed(mailboxId: String, content: Data, accessKey: Data, policy: DeliveryPolicy) async throws {
        attempts += 1
        if attempts == dropConnectionOnAttempt { throw URLError(.networkConnectionLost) }
        if offline.contains(mailboxId) { throw URLError(.networkConnectionLost) }
        guard let device = mailboxes[mailboxId] else {
            throw RelayAPIError.http(status: 403, message: "unknown mailbox")
        }
        deliveries.append(Delivery(mailbox: mailboxId, device: device,
                                   content: try Relay_Content_Content(serializedBytes: content), policy: policy))
    }

    func sendSigned(mailboxId: String, payload: DeviceMessagePayload, clientTimestamp: Int64,
                    policy: DeliveryPolicy) async throws -> SendOutcome {
        try await sendSealed(mailboxId: mailboxId, content: payload.message.data, accessKey: Data(), policy: policy)
        return .ok(serverTimestamp: clientTimestamp)
    }

    /// Text messages delivered to `mailbox`, duplicates included.
    func texts(to mailbox: String) -> [Relay_Content_Content] {
        deliveries.filter { $0.mailbox == mailbox && $0.content.isText }.map(\.content)
    }

    /// What the receiver on `device` keeps: resends dropped.
    func stored(on device: DeviceAddress) -> [Relay_Content_Content] {
        var seen = Set<String>()
        return deliveries.filter { $0.device == device && $0.content.isText }.map(\.content).filter {
            seen.insert("\($0.text.timestamp)|\($0.text.body)").inserted
        }
    }
}

/// Peers' devices as this device knows them, and as a bundle fetch would
/// report them.
@MainActor
final class FakeSessions: OutboxSessions {
    struct IdentityChanged: Error {}

    var known: [String: [OutboxDevice]] = [:]
    /// What `refreshDevices` finds on the relay.
    var onRelay: [String: [OutboxDevice]] = [:]
    var accessKeys: [String: Data] = [:]
    var unacknowledged: Set<String> = []
    private(set) var refreshes: [String] = []

    /// A peer known locally and on the relay with the same devices.
    func addPeer(_ account: String, _ devices: [(UInt32, String)]) {
        let list = devices.map { OutboxDevice(id: $0.0, mailboxId: $0.1, registrationId: 1) }
        known[account] = list
        onRelay[account] = list
        accessKeys[account] = Data(repeating: 7, count: 32)
    }

    func knownDevices(of account: String) -> [OutboxDevice] { known[account] ?? [] }

    func refreshDevices(of account: String) async throws {
        refreshes.append(account)
        if let devices = onRelay[account] {
            known[account] = devices
            if accessKeys[account] == nil { accessKeys[account] = Data(repeating: 7, count: 32) }
        }
    }

    func accessKey(for account: String) -> Data? { accessKeys[account] }

    func requireAcknowledgedIdentity(of account: String) throws {
        if unacknowledged.contains(account) { throw IdentityChanged() }
    }

    func senderCertificate() async throws -> Data { Data("certificate".utf8) }
    func hasSession(with address: DeviceAddress) throws -> Bool { true }
    func encrypt(_ plaintext: Data, for address: DeviceAddress) throws -> SecureMessage {
        SecureMessage(kind: .message, data: plaintext)
    }
    func sealedEncrypt(_ plaintext: Data, for address: DeviceAddress, senderCertificate: Data) throws -> Data {
        plaintext
    }
    func sealedGroupEncrypt(_ plaintext: Data, distributionId: UUID, senderCertificate: Data,
                            recipients: [DeviceAddress]) throws -> [Data] {
        recipients.map { _ in plaintext }
    }
    func senderKeyDistributionMessage(distributionId: UUID) throws -> Data { Data("skdm".utf8) }
}

/// The stored outgoing messages. `resend` plays the app's Retry.
@MainActor
final class FakeMessages: OutboxMessageSource {
    var states: [String: OutgoingMessageState] = [:]
    var resend: @MainActor (String) async -> Void = { _ in }
    private(set) var resent: [String] = []
    private(set) var scheduledSent: [ScheduledSend] = []

    func outgoingMessageState(_ messageId: String) -> OutgoingMessageState? { states[messageId] }

    func resendMessage(_ messageId: String) async -> Bool {
        guard states[messageId] != nil else { return false }
        resent.append(messageId)
        await resend(messageId)
        return true
    }

    func sendScheduledMessage(_ message: ScheduledSend) async { scheduledSent.append(message) }
    func willSendToGroup(_ group: OutboxGroup) async {}
    func isPermanentSendFailure(_ error: Error) -> Bool { error is FakeSessions.IdentityChanged }
}

/// The kv table.
@MainActor
final class MemoryStorage: OutboxStorage {
    var values: [String: Data] = [:]
    /// The next this-many reads throw, like SQLITE_BUSY.
    var failingReads = 0
    /// Reads of these keys throw, this many times each.
    var failingKeys: [String: Int] = [:]

    struct Busy: Error {}

    func data(forKey key: String) throws -> Data? {
        if let n = failingKeys[key], n > 0 {
            failingKeys[key] = n - 1
            throw Busy()
        }
        try failIfBusy()
        return values[key]
    }

    func setData(_ data: Data?, forKey key: String) { values[key] = data }

    func keys(withPrefix prefix: String) throws -> [String] {
        try failIfBusy()
        return values.keys.filter { $0.hasPrefix(prefix) }.sorted()
    }

    private func failIfBusy() throws {
        guard failingReads > 0 else { return }
        failingReads -= 1
        throw Busy()
    }

    func setJSON<T: Encodable>(_ value: T, forKey key: String) throws {
        values[key] = try JSONEncoder().encode(value)
    }
}

/// An Outbox for `alice` (device 1) wired to fresh fakes.
@MainActor
struct Harness {
    let relay = FakeRelay()
    let sessions = FakeSessions()
    let messages = FakeMessages()
    let storage: MemoryStorage
    let outbox: Outbox

    init(storage: MemoryStorage = MemoryStorage()) {
        self.storage = storage
        outbox = Outbox(transport: relay, storage: storage, ownAccount: "alice", ownDeviceId: 1)
        outbox.sessions = sessions
        outbox.source = messages
        outbox.transientResendDelay = nil
    }

    /// A peer every layer knows, with one mailbox per device.
    func addPeer(_ account: String, _ devices: [(UInt32, String)]) {
        sessions.addPeer(account, devices)
        for (id, mailbox) in devices { relay.addDevice(account, id, mailbox: mailbox) }
    }
}

func text(_ body: String, at timestamp: Int64) -> Relay_Content_Content {
    var content = Relay_Content_Content()
    content.text.body = body
    content.text.timestamp = timestamp
    return content
}

extension Relay_Content_Content {
    var isText: Bool {
        if case .text? = body { return true }
        return false
    }
}
