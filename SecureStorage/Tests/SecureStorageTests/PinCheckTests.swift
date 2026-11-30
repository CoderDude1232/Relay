//
//  PinCheckTests.swift
//  SecureStorageTests
//
//  The PIN check's maths with a software key (the enclave key itself needs a
//  device).
//

import CryptoKit
import Foundation
import Testing

@testable import SecureStorage

@Suite struct PinCheckTests {
    private static func stretched(_ pin: String, _ salt: Data) throws -> Data {
        try PinLockCrypto.stretch(pin: pin, salt: salt)
    }

    @Test func sameKeySamePinMatchesOthersDont() throws {
        let key = P256.KeyAgreement.PrivateKey()
        let salt = PinLockCrypto.newSalt()
        let a = try PinCheckCrypto.tag(for: Self.stretched("123456", salt), using: key)
        #expect(a.count == 32)
        #expect(try PinCheckCrypto.tag(for: Self.stretched("123456", salt), using: key) == a)
        #expect(try PinCheckCrypto.tag(for: Self.stretched("123457", salt), using: key) != a)
        #expect(try PinCheckCrypto.tag(for: Self.stretched("123456", PinLockCrypto.newSalt()), using: key) != a)
    }

    /// Without the device's key the tag can't be reproduced, so a copied check
    /// can't be attacked elsewhere.
    @Test func anotherKeyGivesAnotherTag() throws {
        let stretched = try Self.stretched("123456", PinLockCrypto.newSalt())
        let a = try PinCheckCrypto.tag(for: stretched, using: P256.KeyAgreement.PrivateKey())
        let b = try PinCheckCrypto.tag(for: stretched, using: P256.KeyAgreement.PrivateKey())
        #expect(a != b)
    }
}
