//
//  AccountPasswordKey.swift
//  Relay
//
//  What the app sends the relay instead of the account password (the PIN).
//
//  Current (key2, server README "Account password"): the app blinds
//  H(salt ‖ password) on ristretto255, the relay multiplies it by its password
//  OPRF key, the app unblinds that and stretches it with Argon2id under the
//  account's own random salt. Without the relay's key nobody can test guesses
//  against what the relay stores, not even with a copy of its database, and
//  every guess costs an Argon2id per account.
//
//  Older (key): Argon2id of the password under one salt shared by every
//  account. Sent only while an account's stored password is still of it; the
//  relay then stores the current one instead.
//
//  The chat-list blob's password slot is keyed by a different derivation
//  (AccountStorage.deriveKey, salted with the account id), so none of these
//  can open it, and the password never leaves the phone. The maths is
//  SecureStorage's AccountPasswordCrypto, tested against the relay's.
//

import Foundation
import RelayKit
import SecureStorage

enum AccountPasswordKey {
    /// The older key, for an older relay's (or a development relay's inline)
    /// password prompt, which carries no salt.
    static func proof(for password: String) async throws -> AccountPasswordProof {
        AccountPasswordProof(key: try await olderKey(password))
    }

    private static func olderKey(_ password: String) async throws -> String {
        guard let key = await Task.detached(priority: .userInitiated, operation: {
            AccountPasswordCrypto.olderKey(password)
        }).value else { throw CocoaError(.featureUnsupported) }
        return key
    }

    /// key2 for `password` under `salt`, asking the relay to evaluate the
    /// blinded password through `evaluate`.
    static func key2(
        _ password: String, salt: Data, evaluate: (Data) async throws -> Data
    ) async throws -> String {
        guard let blinded = await Task.detached(priority: .userInitiated, operation: {
            AccountPasswordCrypto.blind(password, salt: salt)
        }).value else { throw CocoaError(.featureUnsupported) }
        let evaluated = try await evaluate(blinded.element)
        guard let key = await Task.detached(priority: .userInitiated, operation: {
            AccountPasswordCrypto.key2(blinded, evaluated: evaluated, salt: salt)
        }).value else { throw RelayAPIError.malformedResponse }
        return key
    }

    /// The proof for a new password, under a fresh random salt.
    static func newProof(for password: String, evaluate: (Data) async throws -> Data) async throws -> AccountPasswordProof {
        let salt = AccountPasswordCrypto.newSalt()
        return AccountPasswordProof(key2: try await key2(password, salt: salt, evaluate: evaluate), salt: salt)
    }

    /// Answers a PIN challenge: key2 under the account's salt, plus the older
    /// key while the relay still stores the account's password as that
    /// (`legacy`), so it can upgrade it. The raw password is never sent, not
    /// even if a relay asks (a malicious one could ask at will).
    static func checking<T>(
        _ password: String, salt: Data?, legacy: Bool,
        evaluate: (Data) async throws -> Data,
        _ request: (AccountPasswordProof) async throws -> T
    ) async throws -> T {
        guard let salt else {
            // A relay from before per-account salts.
            return try await request(proof(for: password))
        }
        let key2 = try await key2(password, salt: salt, evaluate: evaluate)
        let older = legacy ? try await olderKey(password) : nil
        return try await request(AccountPasswordProof(key2: key2, salt: salt, olderKey: older))
    }
}
