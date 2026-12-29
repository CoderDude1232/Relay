//
//  DeliveryQueue.swift
//  SecureStorage
//
//  What this phone still has to send, kept across launches: texts to one
//  person, and the edits, unsends, reactions, receipts and copies for our own
//  devices that used to be lost when a send failed. Each entry holds the
//  message itself and is encrypted for its recipient when it goes, so it isn't
//  tied to a route (the relay, Bluetooth, or a nearby phone) or to keys that
//  may have changed while it waited.
//
//  Entries for one person go in order. The table is in the encrypted database,
//  and triggers drop a text whose message is deleted, unsent or expires.
//

import Foundation

public struct DeliveryQueue: Sendable {
    public enum Kind: String, Sendable {
        case text
        /// An edit, unsend or reaction.
        case control
        case receipt
        /// A copy for our own other devices.
        case sync
    }

    public struct Item: Sendable, Equatable {
        /// A text's is its message id.
        public let id: String
        public let peer: String
        public let kind: Kind
        /// The message it carries, if it's a text.
        public let messageId: String?
        /// Serialized content.proto `Content`, not yet encrypted.
        public let content: Data
        public let clientTimestamp: Int64
        /// One of the recipient's devices that already has it.
        public var skipDevice: UInt32?
        public let createdAt: Int64

        public init(id: String = UUID().uuidString, peer: String, kind: Kind, messageId: String? = nil, content: Data,
                    clientTimestamp: Int64, skipDevice: UInt32? = nil,
                    createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
            self.id = id
            self.peer = peer
            self.kind = kind
            self.messageId = messageId
            self.content = content
            self.clientTimestamp = clientTimestamp
            self.skipDevice = skipDevice
            self.createdAt = createdAt
        }
    }

    private let db: Database

    init(database: Database) { db = database }

    /// Adds an entry at the end; the same id again keeps its place.
    public func add(_ item: Item) throws {
        try db.run("""
            INSERT INTO delivery_queue (id, peer, kind, message_id, content, client_timestamp, skip_device, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET content = excluded.content, skip_device = excluded.skip_device
            """, [.text(item.id), .text(item.peer), .text(item.kind.rawValue), item.messageId.map(SQLValue.text) ?? .null,
                  .blob(item.content), .integer(item.clientTimestamp),
                  item.skipDevice.map { .integer(Int64($0)) } ?? .null, .integer(item.createdAt)])
    }

    /// Everyone something is waiting for.
    public func peers() throws -> [String] {
        try db.query("SELECT peer FROM delivery_queue GROUP BY peer ORDER BY MIN(seq)").compactMap { $0.first?.string }
    }

    /// What's waiting for one person, in order.
    public func items(for peer: String) throws -> [Item] {
        try read("WHERE peer = ? ORDER BY seq", [.text(peer)])
    }

    /// Still there, and so still to be sent?
    public func contains(id: String) throws -> Bool {
        try !db.query("SELECT 1 FROM delivery_queue WHERE id = ?", [.text(id)]).isEmpty
    }

    public func hasItems(for peer: String) throws -> Bool {
        try !db.query("SELECT 1 FROM delivery_queue WHERE peer = ? LIMIT 1", [.text(peer)]).isEmpty
    }

    public func remove(id: String) throws {
        try db.run("DELETE FROM delivery_queue WHERE id = ?", [.text(id)])
    }

    public func removeAll(for peer: String) throws {
        try db.run("DELETE FROM delivery_queue WHERE peer = ?", [.text(peer)])
    }

    /// Takes out and returns texts older than `date`, or everything else.
    public func expire(texts: Bool, before date: Date) throws -> [Item] {
        let clause = "WHERE created_at < ? AND (kind = 'text') = ?"
        let values: [SQLValue] = [.integer(Int64(date.timeIntervalSince1970 * 1000)), .integer(texts ? 1 : 0)]
        return try db.transaction {
            let old = try read(clause + " ORDER BY seq", values)
            try db.run("DELETE FROM delivery_queue " + clause, values)
            return old
        }
    }

    private func read(_ clause: String, _ values: [SQLValue]) throws -> [Item] {
        try db.query("""
            SELECT id, peer, kind, message_id, content, client_timestamp, skip_device, created_at
              FROM delivery_queue \(clause)
            """, values).compactMap { row in
            guard let id = row[0].string, let peer = row[1].string, let kind = row[2].string.flatMap(Kind.init),
                  let content = row[4].data, let clientTimestamp = row[5].int64, let createdAt = row[7].int64
            else { return nil }
            return Item(id: id, peer: peer, kind: kind, messageId: row[3].string, content: content,
                        clientTimestamp: clientTimestamp, skipDevice: row[6].int64.map { UInt32(truncatingIfNeeded: $0) },
                        createdAt: createdAt)
        }
    }
}
