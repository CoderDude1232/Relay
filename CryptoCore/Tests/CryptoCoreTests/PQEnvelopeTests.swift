//
//  PQEnvelopeTests.swift
//  CryptoCoreTests
//
//  The post-quantum envelope layer: round trip, key id, and that a wrong key,
//  a changed header or a changed byte all fail to open.
//

import CryptoKit
import Foundation
import Testing

@testable import CryptoCore

@available(iOS 26.0, macOS 26.0, *)
@Test func pqEnvelopeRoundTrip() throws {
    let key = try XWingMLKEM768X25519.PrivateKey.generate()
    let inner = Data([0x11]) + Data(repeating: 0xAB, count: 300)
    let wrapped = try PQEnvelope.seal(inner, toPublicKey: key.publicKey.rawRepresentation, keyId: 0xDEAD_BEEF)

    #expect(wrapped.first == PQEnvelope.version)
    #expect(PQEnvelope.isWrapped(wrapped))
    #expect(!PQEnvelope.isWrapped(inner))
    #expect(PQEnvelope.keyId(of: wrapped) == 0xDEAD_BEEF)
    #expect(wrapped.count == 5 + PQEnvelope.encapsulatedKeyLength + inner.count + 16)
    #expect(try PQEnvelope.open(wrapped, with: key) == inner)

    // A seed-restored key (how the database keeps it) opens it too.
    let restored = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: key.seedRepresentation, publicKey: nil)
    #expect(try PQEnvelope.open(wrapped, with: restored) == inner)
}

@available(iOS 26.0, macOS 26.0, *)
@Test func pqEnvelopeRejectsTampering() throws {
    let key = try XWingMLKEM768X25519.PrivateKey.generate()
    let other = try XWingMLKEM768X25519.PrivateKey.generate()
    let wrapped = try PQEnvelope.seal(Data("sealed".utf8), toPublicKey: key.publicKey.rawRepresentation, keyId: 7)

    #expect(throws: (any Error).self) { try PQEnvelope.open(wrapped, with: other) }

    var header = wrapped
    header[4] ^= 0x01 // key id
    #expect(throws: (any Error).self) { try PQEnvelope.open(header, with: key) }

    var body = wrapped
    body[body.count - 1] ^= 0x01
    #expect(throws: (any Error).self) { try PQEnvelope.open(body, with: key) }

    #expect(throws: PQEnvelope.Failure.badPublicKey) {
        try PQEnvelope.seal(Data(), toPublicKey: Data(repeating: 0, count: 32), keyId: 1)
    }
}
