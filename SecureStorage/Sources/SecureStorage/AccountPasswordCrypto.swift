//
//  AccountPasswordCrypto.swift
//  SecureStorage
//
//  The account password's (the PIN's) keys, as the app sends them to the
//  relay (server README "Account password"). The password never leaves the
//  device.
//
//  key2: blind H(salt ‖ password) on ristretto255, have the relay multiply it
//  by its password OPRF key k, unblind to k·H(salt ‖ password), then Argon2id
//  under the account's own salt. Without k nobody can test guesses against
//  what the relay stores, even with its database; with k each guess still
//  costs an Argon2id per account.
//
//  olderKey: Argon2id of the password under one salt shared by every account,
//  sent only while the relay still stores an account's password as that.
//
//  Pinned to the Go relay by a test vector (AccountPasswordCryptoTests,
//  server/internal/api/password_oprf_test.go).
//

import Clibsodium
import CryptoKit
import Foundation
import Security

public enum AccountPasswordCrypto {
    public static let saltSize = 16
    private static let hashToGroupDomain = Data("Relay-AccountPassword-v2-h2g".utf8)
    private static let stretchSaltLabel = Data("relay-account-password-key-v2".utf8)
    private static let olderSaltLabel = Data("relay-account-password-key-v1".utf8)

    private static let initOnce: Int32 = sodium_init()

    public static func newSalt() -> Data {
        var salt = [UInt8](repeating: 0, count: saltSize)
        precondition(SecRandomCopyBytes(kSecRandomDefault, saltSize, &salt) == errSecSuccess, "SecRandomCopyBytes failed")
        return Data(salt)
    }

    /// The older key: Argon2id under the salt shared by every account.
    public static func olderKey(_ password: String) -> String? {
        let salt = Array(SHA256.hash(data: olderSaltLabel).prefix(Int(crypto_pwhash_SALTBYTES)))
        return argon2id(Array(password.utf8), salt: salt)
    }

    /// B = r·H(salt ‖ password), and the r that unblinds the relay's answer.
    public struct Blinded: Sendable {
        public let element: Data
        fileprivate let r: [UInt8]
    }

    public static func blind(_ password: String, salt: Data) -> Blinded? {
        _ = initOnce
        var r = [UInt8](repeating: 0, count: 32)
        crypto_core_ristretto255_scalar_random(&r)
        return blind(password, salt: salt, r: r)
    }

    static func blind(_ password: String, salt: Data, r: [UInt8]) -> Blinded? {
        _ = initOnce
        guard salt.count == saltSize, !password.isEmpty else { return nil }
        var hasher = SHA512()
        hasher.update(data: hashToGroupDomain)
        hasher.update(data: salt)
        hasher.update(data: Data(password.utf8))
        let digest = [UInt8](hasher.finalize())
        var point = [UInt8](repeating: 0, count: 32)
        guard crypto_core_ristretto255_from_hash(&point, digest) == 0 else { return nil }
        var b = [UInt8](repeating: 0, count: 32)
        guard crypto_scalarmult_ristretto255(&b, r, point) == 0 else { return nil }
        return Blinded(element: Data(b), r: r)
    }

    /// key2 from the relay's answer E = k·B. Rejects anything that isn't a
    /// valid, non-identity point.
    public static func key2(_ blinded: Blinded, evaluated: Data, salt: Data) -> String? {
        _ = initOnce
        guard salt.count == saltSize, evaluated.count == 32,
              crypto_core_ristretto255_is_valid_point([UInt8](evaluated)) == 1 else { return nil }
        var rInv = [UInt8](repeating: 0, count: 32)
        guard crypto_core_ristretto255_scalar_invert(&rInv, blinded.r) == 0 else { return nil }
        defer { sodium_memzero(&rInv, rInv.count) }
        var n = [UInt8](repeating: 0, count: 32)
        guard crypto_scalarmult_ristretto255(&n, rInv, [UInt8](evaluated)) == 0 else { return nil }
        defer { sodium_memzero(&n, n.count) }
        let stretchSalt = Array(SHA256.hash(data: stretchSaltLabel + salt).prefix(Int(crypto_pwhash_SALTBYTES)))
        return argon2id(n, salt: stretchSalt)
    }

    /// Argon2id (Argon2id.hash's parameters), base64url.
    static func argon2id(_ input: [UInt8], salt: [UInt8]) -> String? {
        guard var key = Argon2id.hash(input, salt: salt) else { return nil }
        defer { sodium_memzero(&key, key.count) }
        return Data(key).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
