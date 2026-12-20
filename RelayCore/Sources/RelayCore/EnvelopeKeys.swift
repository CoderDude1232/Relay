//
//  EnvelopeKeys.swift
//  RelayCore
//
//  This device's post-quantum envelope keys (CryptoCore.PQEnvelope), kept in
//  the encrypted database so the notification extension can open envelopes
//  too. A new key is made every 30 days; replaced keys stay usable for 30 more,
//  which covers the relay's 14-day queue and senders' cached copies.
//

import CryptoCore
import CryptoKit
import Foundation
import SecureStorage

@available(iOS 26.0, macOS 26.0, *)
public struct EnvelopeKeys: Sendable {
    public struct Current: Sendable {
        public let keyId: UInt32
        public let publicKey: Data
        /// True until the relay has confirmed this key.
        public let needsUpload: Bool
    }

    private struct Stored: Codable {
        let seed: Data
        let createdAt: Date
        var retiredAt: Date?
    }

    static let rotateAfter: TimeInterval = 30 * 24 * 3600
    static let keepRetiredFor: TimeInterval = 30 * 24 * 3600
    private static let prefix = "envelope-key:"
    private static let currentKey = "envelope-key-current"
    private static let publishedKey = "envelope-key-published"

    private let database: Database

    public init(storage: SecureStore) {
        database = storage.database
    }

    /// The key to publish, made or rotated first when due.
    public func current(now: Date = Date()) throws -> Current {
        var id = try readId(Self.currentKey)
        if let existing = id, let stored = try read(existing), now.timeIntervalSince(stored.createdAt) < Self.rotateAfter {
            // Current and not yet due.
        } else {
            let fresh = try XWingMLKEM768X25519.PrivateKey.generate()
            var newId: UInt32
            repeat { newId = UInt32.random(in: 1...UInt32.max) } while try read(newId) != nil
            try database.transaction {
                if let old = id, var stored = try read(old) {
                    stored.retiredAt = now
                    try write(stored, id: old)
                }
                try write(Stored(seed: fresh.seedRepresentation, createdAt: now), id: newId)
                try writeId(newId, Self.currentKey)
            }
            id = newId
            try prune(now: now)
        }
        guard let keyId = id, let key = try privateKey(keyId) else { throw PQEnvelope.Failure.malformed }
        return Current(
            keyId: keyId,
            publicKey: key.publicKey.rawRepresentation,
            needsUpload: try readId(Self.publishedKey) != keyId
        )
    }

    public func markPublished(_ keyId: UInt32) throws {
        try writeId(keyId, Self.publishedKey)
    }

    /// The private key for `keyId`, if this device still has it.
    public func privateKey(_ keyId: UInt32) throws -> XWingMLKEM768X25519.PrivateKey? {
        guard let stored = try read(keyId) else { return nil }
        return try XWingMLKEM768X25519.PrivateKey(seedRepresentation: stored.seed, publicKey: nil)
    }

    /// Opens `data` if it's a wrapped envelope; returns it unchanged otherwise.
    public func unwrap(_ data: Data) throws -> Data {
        guard let keyId = PQEnvelope.keyId(of: data) else { return data }
        guard let key = try privateKey(keyId) else { throw PQEnvelope.Failure.malformed }
        return try PQEnvelope.open(data, with: key)
    }

    private func prune(now: Date) throws {
        let rows = try database.query("SELECT key, value FROM kv WHERE key LIKE ?", [.text(Self.prefix + "%")])
        for row in rows {
            guard let name = row.first?.string, let data = row.last?.data,
                  let stored = try? JSONDecoder().decode(Stored.self, from: data),
                  let retired = stored.retiredAt, now.timeIntervalSince(retired) > Self.keepRetiredFor else { continue }
            try database.run("DELETE FROM kv WHERE key = ?", [.text(name)])
        }
    }

    private func read(_ id: UInt32) throws -> Stored? {
        guard let data = try database.query("SELECT value FROM kv WHERE key = ?", [.text(Self.prefix + String(id))])
            .first?.first?.data else { return nil }
        return try JSONDecoder().decode(Stored.self, from: data)
    }

    private func write(_ stored: Stored, id: UInt32) throws {
        try database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                         [.text(Self.prefix + String(id)), .blob(try JSONEncoder().encode(stored))])
    }

    private func readId(_ name: String) throws -> UInt32? {
        guard let value = try database.query("SELECT value FROM kv WHERE key = ?", [.text(name)])
            .first?.first?.data, let text = String(data: value, encoding: .utf8) else { return nil }
        return UInt32(text)
    }

    private func writeId(_ id: UInt32, _ name: String) throws {
        try database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                         [.text(name), .blob(Data(String(id).utf8))])
    }
}
