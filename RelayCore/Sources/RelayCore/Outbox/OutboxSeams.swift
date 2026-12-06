//
//  OutboxSeams.swift
//  RelayCore
//
//  What the Outbox needs from the rest of the app, as small protocols: the
//  relay (transport), our Signal sessions and peers' devices (sessions), the
//  stored chat messages it resends (message source), and the kv table
//  (storage). Production adapters for the relay and the kv table are here;
//  the app conforms to the other two.
//

import CryptoCore
import Foundation
import RelayKit
import SecureStorage

// MARK: - Transport

/// The relay. Two adapters: `RelayOutboxTransport` (the real one) and an
/// in-memory relay in the tests.
@MainActor
public protocol OutboxTransport: AnyObject {
    /// Sealed sender: the relay never learns who sent it. Throws
    /// `RelayAPIError.http(403, …)` for a rotated mailbox or access key.
    func sendSealed(mailboxId: String, content: Data, accessKey: Data, policy: DeliveryPolicy) async throws
    /// Authenticated send over the WebSocket, for our own devices when we
    /// have no access key for our own account.
    func sendSigned(mailboxId: String, payload: DeviceMessagePayload, clientTimestamp: Int64,
                    policy: DeliveryPolicy) async throws -> SendOutcome
}

/// The relay over `RelayAPIClient` (sealed, REST) and the app's WebSocket
/// (signed).
@MainActor
public final class RelayOutboxTransport: OutboxTransport {
    private let api: RelayAPIClient
    /// The live WebSocket, if any. Set once the owner can capture itself.
    public var socket: () -> RelayWebSocket? = { nil }

    public init(api: RelayAPIClient) {
        self.api = api
    }

    public func sendSealed(mailboxId: String, content: Data, accessKey: Data, policy: DeliveryPolicy) async throws {
        _ = try await api.sendSealed(
            mailboxId: mailboxId, type: .message, content: content, accessKey: accessKey,
            ephemeral: policy.ephemeral, silent: policy.silent, noPush: policy.noPush
        )
    }

    public func sendSigned(mailboxId: String, payload: DeviceMessagePayload, clientTimestamp: Int64,
                           policy: DeliveryPolicy) async throws -> SendOutcome {
        guard let socket = socket() else { throw RelayWebSocketError.notConnected }
        return try await socket.send(
            to: mailboxId, messages: [payload], clientTimestamp: clientTimestamp,
            ephemeral: policy.ephemeral, silent: policy.silent, noPush: policy.noPush
        )
    }
}

// MARK: - Sessions

/// Our Signal sessions and what we know of each account's devices. The app
/// implements it over CryptoEngine and its bundle fetch, which also runs the
/// key-directory and safety-number checks.
@MainActor
public protocol OutboxSessions: AnyObject {
    /// The devices last fetched for `account` (excluding this device for our own).
    func knownDevices(of account: String) -> [OutboxDevice]
    /// Re-fetches `account`'s prekey bundles, rebuilding sessions, the device
    /// list and the access key. Throws on a safety-number change.
    func refreshDevices(of account: String) async throws
    /// The sealed-sender access key for `account`, if we have one.
    func accessKey(for account: String) -> Data?
    /// Throws if `account`'s safety number changed and the user hasn't
    /// acknowledged it.
    func requireAcknowledgedIdentity(of account: String) throws
    /// This device's sealed-sender certificate.
    func senderCertificate() async throws -> Data

    func hasSession(with address: DeviceAddress) throws -> Bool
    func encrypt(_ plaintext: Data, for address: DeviceAddress) throws -> SecureMessage
    func sealedEncrypt(_ plaintext: Data, for address: DeviceAddress, senderCertificate: Data) throws -> Data
    /// One sealed blob per recipient, in order.
    func sealedGroupEncrypt(_ plaintext: Data, distributionId: UUID, senderCertificate: Data,
                            recipients: [DeviceAddress]) throws -> [Data]
    func senderKeyDistributionMessage(distributionId: UUID) throws -> Data
}

// MARK: - Message source

/// The stored state of an outgoing chat message, as the resend check needs it.
public struct OutgoingMessageState: Sendable, Equatable {
    public let timestamp: Int64
    public let status: MessageStatus

    public init(timestamp: Int64, status: MessageStatus) {
        self.timestamp = timestamp
        self.status = status
    }
}

/// The chat messages behind the queue. The Outbox decides when to resend;
/// the app rebuilds a message (attachments, previews) and sends it again.
@MainActor
public protocol OutboxMessageSource: AnyObject {
    /// nil if the message is gone.
    func outgoingMessageState(_ messageId: String) -> OutgoingMessageState?
    /// Sends a failed message again, through `Outbox.sendMessage`. False if
    /// the message can't be found.
    func resendMessage(_ messageId: String) async -> Bool
    /// Composes and sends a scheduled message that has come due.
    func sendScheduledMessage(_ message: ScheduledSend) async
    /// Called before a group message fans out (profiles to new members).
    func willSendToGroup(_ group: OutboxGroup) async
    /// An app error that resending can't fix (a missing group, an oversized
    /// attachment, a changed safety number).
    func isPermanentSendFailure(_ error: Error) -> Bool
}

// MARK: - Storage

/// The encrypted kv table.
@MainActor
public protocol OutboxStorage: AnyObject {
    /// nil only when the key is absent; a failed read throws.
    func data(forKey key: String) throws -> Data?
    /// nil deletes.
    func setData(_ data: Data?, forKey key: String)
    func keys(withPrefix prefix: String) throws -> [String]
}

/// `OutboxStorage` over the SQLCipher `kv` table.
@MainActor
public final class DatabaseOutboxStorage: OutboxStorage {
    private let database: Database

    public init(database: Database) {
        self.database = database
    }

    public func data(forKey key: String) throws -> Data? {
        try database.query("SELECT value FROM kv WHERE key = ?", [.text(key)]).first?.first?.data
    }

    public func setData(_ data: Data?, forKey key: String) {
        if let data {
            try? database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)", [.text(key), .blob(data)])
        } else {
            try? database.run("DELETE FROM kv WHERE key = ?", [.text(key)])
        }
    }

    public func keys(withPrefix prefix: String) throws -> [String] {
        let rows = try database.query("SELECT key FROM kv WHERE substr(key, 1, ?) = ?",
                                      [.integer(Int64(prefix.count)), .text(prefix)])
        return rows.compactMap { $0.first?.string }
    }
}
