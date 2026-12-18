//
//  PQEnvelope.swift
//  CryptoCore
//
//  A post-quantum layer around sealed-sender messages. libsignal's sealed
//  sender hides the sender behind an X25519 layer; a recording of it could be
//  opened by a future quantum computer, which would reveal who wrote to whom
//  (the message itself stays protected by the PQ ratchet inside). This layer
//  adds HPKE with X-Wing (ML-KEM-768 + X25519) to a per-device envelope key, so
//  the envelope holds up as long as either half does.
//
//  Wire format:
//    0x51 ‖ keyId (4, big-endian) ‖ encapsulated key (1120) ‖ AES-GCM ciphertext
//  HPKE base mode, X-Wing / HKDF-SHA256 / AES-256-GCM. The info string names
//  the version and key id; the first five bytes are also authenticated.
//
//  Each device publishes its envelope key's public half signed by the account
//  identity key (`signedMessage`), so the relay can't hand out its own key.
//

import CryptoKit
import Foundation

@available(iOS 26.0, macOS 26.0, *)
public enum PQEnvelope {
    public static let version: UInt8 = 0x51
    static let headerLength = 5
    public static let encapsulatedKeyLength = 1120
    public static let publicKeyLength = 1216
    static let ciphersuite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256

    public enum Failure: Error, Equatable {
        case malformed
        case badPublicKey
    }

    /// True when `data` starts like a wrapped envelope. libsignal's sealed
    /// sender messages start with 0x11, 0x22 or 0x23, never 0x51.
    public static func isWrapped(_ data: Data) -> Bool {
        data.count > headerLength + encapsulatedKeyLength + 16 && data.first == version
    }

    /// The key id a wrapped envelope was sealed to.
    public static func keyId(of data: Data) -> UInt32? {
        guard isWrapped(data) else { return nil }
        return data.dropFirst().prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// Seals `inner` (a libsignal sealed-sender message) to a device's
    /// envelope key.
    public static func seal(_ inner: Data, toPublicKey publicKey: Data, keyId: UInt32) throws -> Data {
        guard publicKey.count == publicKeyLength,
              let key = try? XWingMLKEM768X25519.PublicKey(rawRepresentation: publicKey) else {
            throw Failure.badPublicKey
        }
        let header = Data([version]) + bigEndian(keyId)
        var sender = try HPKE.Sender(recipientKey: key, ciphersuite: ciphersuite, info: info(keyId))
        let ciphertext = try sender.seal(inner, authenticating: header)
        return header + sender.encapsulatedKey + ciphertext
    }

    /// Opens a wrapped envelope with the private key its header names.
    public static func open(_ data: Data, with privateKey: XWingMLKEM768X25519.PrivateKey) throws -> Data {
        guard let keyId = keyId(of: data) else { throw Failure.malformed }
        let bytes = Data(data)
        let header = bytes.prefix(headerLength)
        let encapsulated = bytes.dropFirst(headerLength).prefix(encapsulatedKeyLength)
        let ciphertext = bytes.dropFirst(headerLength + encapsulatedKeyLength)
        var recipient = try HPKE.Recipient(
            privateKey: privateKey, ciphersuite: ciphersuite,
            info: info(keyId), encapsulatedKey: Data(encapsulated)
        )
        return try recipient.open(Data(ciphertext), authenticating: Data(header))
    }

    /// What the identity key signs when a device publishes an envelope key.
    public static func signedMessage(keyId: UInt32, publicKey: Data) -> Data {
        Data("relay-envelope-key-v1".utf8) + bigEndian(keyId) + publicKey
    }

    private static func info(_ keyId: UInt32) -> Data {
        Data("relay-pq-envelope-v1".utf8) + bigEndian(keyId)
    }

    private static func bigEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
