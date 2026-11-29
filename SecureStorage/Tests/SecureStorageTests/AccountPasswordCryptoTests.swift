//
//  AccountPasswordCryptoTests.swift
//  SecureStorageTests
//
//  The account password's keys. The relay is played by a local scalar; the
//  vector pins the maths to server/internal/api/password_oprf_test.go (Go).
//

import Clibsodium
import CryptoKit
import Foundation
import Testing

@testable import SecureStorage

@Suite struct AccountPasswordCryptoTests {
    private static func hex(_ s: String) -> Data {
        var data = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            data.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return data
    }

    private static func evaluate(_ scalar: Data, _ blinded: Data) -> Data {
        var out = [UInt8](repeating: 0, count: 32)
        precondition(crypto_scalarmult_ristretto255(&out, [UInt8](scalar), [UInt8](blinded)) == 0)
        return Data(out)
    }

    private static func randomScalar() -> Data {
        var k = [UInt8](repeating: 0, count: 32)
        crypto_core_ristretto255_scalar_random(&k)
        return Data(k)
    }

    private static func key2(_ password: String, salt: Data, relayKey: Data) throws -> String {
        let blinded = try #require(AccountPasswordCrypto.blind(password, salt: salt))
        return try #require(AccountPasswordCrypto.key2(blinded, evaluated: evaluate(relayKey, blinded.element), salt: salt))
    }

    /// Same key2 as the Go relay's vector for the same inputs.
    @Test func matchesServerVector() throws {
        _ = sodium_init()
        let scalar = Self.hex("e9962f0cd6ca51f41cc498a6b390150eccafd28a5586c9eccee5ea79fe841a02")
        let salt = Self.hex("000102030405060708090a0b0c0d0e0f")
        // r = SHA-512("vector blind") reduced mod ℓ, as the Go test makes it.
        var r = [UInt8](repeating: 0, count: 32)
        crypto_core_ristretto255_scalar_reduce(&r, [UInt8](SHA512.hash(data: Data("vector blind".utf8))))
        let blinded = try #require(AccountPasswordCrypto.blind("correct horse 1234", salt: salt, r: r))
        let key = AccountPasswordCrypto.key2(blinded, evaluated: Self.evaluate(scalar, blinded.element), salt: salt)
        #expect(key == "aaGS7787aw0YnFOG25QBRjiypOfxUc2g01rANUTPl4U")
    }

    @Test func dependsOnPasswordSaltAndRelayKey() throws {
        let salt = AccountPasswordCrypto.newSalt()
        let relayKey = Self.randomScalar()
        let a = try Self.key2("123456", salt: salt, relayKey: relayKey)
        #expect(try Self.key2("123456", salt: salt, relayKey: relayKey) == a)
        #expect(try Self.key2("123457", salt: salt, relayKey: relayKey) != a)
        #expect(try Self.key2("123456", salt: AccountPasswordCrypto.newSalt(), relayKey: relayKey) != a)
        #expect(try Self.key2("123456", salt: salt, relayKey: Self.randomScalar()) != a)
    }

    @Test func blindingHidesThePassword() throws {
        let salt = AccountPasswordCrypto.newSalt()
        let one = try #require(AccountPasswordCrypto.blind("123456", salt: salt))
        let two = try #require(AccountPasswordCrypto.blind("123456", salt: salt))
        #expect(one.element != two.element)
    }

    @Test func rejectsABadAnswer() throws {
        let salt = AccountPasswordCrypto.newSalt()
        let blinded = try #require(AccountPasswordCrypto.blind("123456", salt: salt))
        #expect(AccountPasswordCrypto.key2(blinded, evaluated: Data(count: 32), salt: salt) == nil)
        #expect(AccountPasswordCrypto.key2(blinded, evaluated: Data([1, 2, 3]), salt: salt) == nil)
    }

    /// The older key is what the app sent before; unchanged.
    @Test func olderKeyIsStable() {
        let a = AccountPasswordCrypto.olderKey("123456")
        #expect(a != nil)
        #expect(AccountPasswordCrypto.olderKey("123456") == a)
        #expect(AccountPasswordCrypto.olderKey("123457") != a)
    }
}
