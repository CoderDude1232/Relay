//
//  PinCheck.swift
//  SecureStorage
//
//  The on-device check for the "ask" mode PIN and the distress PIN. A plain
//  salted hash in the Keychain can be copied off the phone and every 6-digit
//  PIN tried in minutes, which would reveal the PIN and tell an examiner which
//  PIN not to type. So the check is tied to this iPhone's Secure Enclave:
//
//    tag = HKDF(ECDH(enclave key, d·G), "Relay-PINCheck-v1-tag")
//    d   = SHA-256("Relay-PINCheck-v1" ‖ PBKDF2(PIN, salt) ‖ counter)
//
//  The enclave key can't leave the enclave, so each guess needs one enclave
//  operation on this phone, on top of PBKDF2's 600,000 rounds. Nothing in a
//  copy of the Keychain or a backup lets anyone test PINs elsewhere. The key is
//  usable only while the phone is unlocked, and never leaves this device.
//

import CryptoKit
import Foundation
import Security

public enum PinCheckCrypto {
    private static let pointDomain = Data("Relay-PINCheck-v1".utf8)
    private static let tagInfo = Data("Relay-PINCheck-v1-tag".utf8)

    /// The public point d·G for a stretched PIN. d is SHA-256 of the input with
    /// a counter, taken again in the (2⁻³² likely) case it isn't a valid scalar.
    static func point(for stretched: Data) -> P256.KeyAgreement.PublicKey {
        var counter: UInt8 = 0
        while true {
            let d = Data(SHA256.hash(data: pointDomain + stretched + Data([counter])))
            if let key = try? P256.KeyAgreement.PrivateKey(rawRepresentation: d) {
                return key.publicKey
            }
            counter &+= 1
        }
    }

    static func tag(sharedSecret: SharedSecret) -> Data {
        sharedSecret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: tagInfo, outputByteCount: 32)
            .withUnsafeBytes { Data($0) }
    }

    /// With a software key, for tests and the simulator.
    static func tag(for stretched: Data, using key: P256.KeyAgreement.PrivateKey) throws -> Data {
        tag(sharedSecret: try key.sharedSecretFromKeyAgreement(with: point(for: stretched)))
    }
}

extension KeychainSecureStore {
    private static let pinCheckKeyItem = "pin-lock.check-key"

    /// The PIN check tag for a stretched PIN (see the file comment), made with
    /// this iPhone's enclave key, which is created on first use. Throws while
    /// the phone is locked.
    public func pinCheckTag(_ stretched: Data) throws -> Data {
        let point = PinCheckCrypto.point(for: stretched)
        if SecureEnclave.isAvailable {
            let key: SecureEnclave.P256.KeyAgreement.PrivateKey
            if let stored = try read(Self.pinCheckKeyItem) {
                key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: stored)
            } else {
                var error: Unmanaged<CFError>?
                guard let access = SecAccessControlCreateWithFlags(
                    nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, &error
                ) else {
                    throw StorageError.secureEnclave("pin check access control: \(String(describing: error?.takeRetainedValue()))")
                }
                key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
                try write(Self.pinCheckKeyItem, data: key.dataRepresentation,
                          accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
            }
            return PinCheckCrypto.tag(sharedSecret: try key.sharedSecretFromKeyAgreement(with: point))
        }
        #if targetEnvironment(simulator)
        // No enclave: a software key in the Keychain (simulator only).
        let key: P256.KeyAgreement.PrivateKey
        if let stored = try read(Self.pinCheckKeyItem) {
            key = try P256.KeyAgreement.PrivateKey(rawRepresentation: stored)
        } else {
            key = P256.KeyAgreement.PrivateKey()
            try write(Self.pinCheckKeyItem, data: key.rawRepresentation,
                      accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
        }
        return PinCheckCrypto.tag(sharedSecret: try key.sharedSecretFromKeyAgreement(with: point))
        #else
        throw StorageError.secureEnclave("pin check: no Secure Enclave")
        #endif
    }
}
