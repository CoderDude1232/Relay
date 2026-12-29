//
//  NearbyCrypto.swift
//  RelayKit
//
//  The encryption between two phones on a Bluetooth link (docs/NEARBY.md).
//  Messages inside are already end-to-end encrypted; this layer hides who is
//  talking from anyone listening, and lets two contacts recognise each other
//  without telling a stranger who either of them is.
//
//  1. Each side sends a fresh X25519 key. Everything after is encrypted under
//     keys from that exchange, so a listener sees only sizes.
//  2. The connecting phone sends a fixed number of tags, one for each contact
//     it would talk to and random bytes for the rest. A tag is an HMAC, over
//     this connection's keys, under a secret only the two contacts can work
//     out (from their Relay identity keys). To anyone else it's noise.
//  3. The other phone answers with its own tag for the contact it recognised,
//     or random bytes. Both then mix the contact secret into the keys, so a
//     phone in the middle can't stay in the conversation.
//

import CryptoKit
import Foundation

/// Someone this phone would talk to over Bluetooth, and the secret it shares
/// with them.
public struct NearbyContact: Sendable {
    /// Account id.
    public let id: String
    public let secret: SymmetricKey

    public init(id: String, secret: SymmetricKey) {
        self.id = id
        self.secret = secret
    }

    /// The secret two contacts share, from the agreement of their identity
    /// keys. Never used for anything but recognising each other nearby.
    public static func secret(fromIdentityAgreement agreement: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: agreement), salt: Data("relay-nearby-1".utf8),
                               info: Data("contact".utf8), outputByteCount: 32)
    }
}

enum NearbyError: Error {
    case malformed
    case closed
    case timedOut
}

struct NearbyHandshake {
    static let magic = Data("RLN1".utf8)
    static let helloLength = 4 + 32
    static let tagLength = 16
    /// Always this many tags, so the number of contacts stays private.
    static let tagCount = 256

    private let key = Curve25519.KeyAgreement.PrivateKey()
    let isInitiator: Bool
    var hello: Data { Self.magic + key.publicKey.rawRepresentation }

    init(isInitiator: Bool) { self.isInitiator = isInitiator }

    func finish(theirHello: Data) throws -> NearbyKeys {
        guard theirHello.count == Self.helloLength, theirHello.prefix(4) == Self.magic else { throw NearbyError.malformed }
        let theirs = Data(theirHello)
        // Our own hello coming back is a reflection, not a phone.
        guard theirs != hello else { throw NearbyError.malformed }
        let shared = try key.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(theirs.dropFirst(4))))
        let transcript = Data(SHA256.hash(data: isInitiator ? hello + theirs : theirs + hello))
        return NearbyKeys(root: shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
                                                               sharedInfo: Data("relay-nearby-1 root".utf8),
                                                               outputByteCount: 32),
                          transcript: transcript, isInitiator: isInitiator)
    }

    static func tag(_ contact: NearbyContact, initiator: Bool, transcript: Data) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: Data((initiator ? "i" : "r").utf8) + transcript, using: contact.secret)
        return Data(mac).prefix(tagLength)
    }

    static func randomBytes(_ count: Int) -> Data {
        SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    /// The connecting phone's tags, in random order.
    static func offer(_ contacts: [NearbyContact], transcript: Data) -> Data {
        var tags = contacts.prefix(tagCount).map { tag($0, initiator: true, transcript: transcript) }
        while tags.count < tagCount { tags.append(randomBytes(tagLength)) }
        tags.shuffle()
        return tags.reduce(into: Data(capacity: tagCount * tagLength)) { $0.append($1) }
    }

    /// The contact who made an offer, if it's one of ours.
    static func recognise(offer: Data, contacts: [NearbyContact], transcript: Data) -> NearbyContact? {
        guard offer.count == tagCount * tagLength else { return nil }
        let bytes = Data(offer)
        let tags = Set((0..<tagCount).map { Data(bytes[($0 * tagLength)..<(($0 + 1) * tagLength)]) })
        return contacts.first { tags.contains(Data(tag($0, initiator: true, transcript: transcript))) }
    }

    static func answer(to contact: NearbyContact?, transcript: Data) -> Data {
        contact.map { Data(tag($0, initiator: false, transcript: transcript)) } ?? randomBytes(tagLength)
    }

    /// Which of the contacts offered has answered.
    static func recognise(answer: Data, contacts: [NearbyContact], transcript: Data) -> NearbyContact? {
        contacts.prefix(tagCount).first { Data(tag($0, initiator: false, transcript: transcript)) == Data(answer) }
    }
}

/// The two directions' keys and counters.
struct NearbyKeys {
    /// The same on both phones, different on every connection.
    let transcript: Data
    private let root: SymmetricKey
    private let isInitiator: Bool
    private var sendKey: SymmetricKey
    private var receiveKey: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    fileprivate init(root: SymmetricKey, transcript: Data, isInitiator: Bool) {
        self.root = root
        self.transcript = transcript
        self.isInitiator = isInitiator
        let i2r = HKDF<SHA256>.expand(pseudoRandomKey: root, info: Data("i2r".utf8), outputByteCount: 32)
        let r2i = HKDF<SHA256>.expand(pseudoRandomKey: root, info: Data("r2i".utf8), outputByteCount: 32)
        sendKey = isInitiator ? i2r : r2i
        receiveKey = isInitiator ? r2i : i2r
    }

    /// New keys that need the contact secret too.
    func bound(to contact: NearbyContact) -> NearbyKeys {
        let rootBytes = root.withUnsafeBytes { Data($0) }
        let secret = contact.secret.withUnsafeBytes { Data($0) }
        return NearbyKeys(root: HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: rootBytes + secret),
                                                       salt: transcript, info: Data("relay-nearby-1 contact".utf8),
                                                       outputByteCount: 32),
                          transcript: transcript, isInitiator: isInitiator)
    }

    private static func nonce(_ n: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: n.bigEndian) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    static let overhead = 16

    mutating func seal(_ plain: Data) throws -> Data {
        let box = try ChaChaPoly.seal(plain, using: sendKey, nonce: Self.nonce(sent))
        sent += 1
        return box.ciphertext + box.tag
    }

    mutating func open(_ sealed: Data) throws -> Data {
        guard sealed.count >= Self.overhead else { throw NearbyError.malformed }
        let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(received), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
        let plain = try ChaChaPoly.open(box, using: receiveKey)
        received += 1
        return plain
    }
}
