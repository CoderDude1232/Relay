//
//  Argon2id.swift
//  SecureStorage
//
//  Argon2id for every password and PIN the app stretches, from the vendored
//  reference implementation (CArgon2). Not libsodium's crypto_pwhash: SQLCipher
//  bundles libtomcrypt, whose blake2b_init clashes with the one libsodium's
//  Argon2 calls, and the linker can bind the wrong one (a crash). The output
//  is the same as crypto_pwhash(…, ARGON2ID13) with the same limits, so keys
//  derived before the switch still match.
//

import CArgon2
import Foundation

public enum Argon2id {
    /// libsodium's OPSLIMIT_MODERATE.
    public static let moderatePasses: UInt32 = 3
    /// libsodium's MEMLIMIT_INTERACTIVE (64 MiB), in KiB.
    public static let interactiveMemoryKiB: UInt32 = 64 * 1024

    /// Argon2id v1.3, one lane, moderate passes over interactive memory: the
    /// parameters every Relay derivation uses. Nil for an empty input, a salt
    /// shorter than 8 bytes, or a failure.
    public static func hash(_ input: [UInt8], salt: [UInt8], outputLength: Int = 32) -> [UInt8]? {
        guard !input.isEmpty, salt.count >= 8, outputLength >= 4 else { return nil }
        var out = [UInt8](repeating: 0, count: outputLength)
        let rc = input.withUnsafeBytes { pw in
            salt.withUnsafeBytes { s in
                out.withUnsafeMutableBytes { o in
                    relay_argon2id_raw(moderatePasses, interactiveMemoryKiB,
                                       pw.baseAddress, pw.count, s.baseAddress, s.count,
                                       o.baseAddress, o.count)
                }
            }
        }
        return rc == 0 ? out : nil
    }
}
