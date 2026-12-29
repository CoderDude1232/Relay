//
//  NearbyDeliveryTests.swift
//  RelayCoreTests
//
//  The same message can come over Bluetooth and, days later, from the relay
//  (docs/NEARBY.md). Two accounts with real keys and sealed messages, checking
//  that each shows once whatever happened to it in between.
//

import CryptoCore
import CryptoKit
import Foundation
import LibSignalClient
import RelayKit
import SecureStorage
import Testing

@testable import RelayCore

private final class TestCredentials: IdentityCredentialProviding {
    let identity = IdentityKeyPair.generate()
    func identityKeyPair() throws -> IdentityKeyPair { identity }
    func registrationId() throws -> UInt32 { 7 }
}

private struct Account {
    let name: String
    let storage: SecureStore
    let engine: CryptoEngine
    let credentials = TestCredentials()

    init(_ name: String) throws {
        self.name = name
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("nearby-\(UUID().uuidString).db").path
        storage = try SecureStore(path: path, key: .random(), credentials: credentials)
        engine = try storage.makeCryptoEngine(accountId: name, deviceId: 1)
    }
}

private struct Chat {
    let ann: Account
    let bob: Account
    private let trustRoot = IdentityKeyPair.generate()
    private let certificate: Data
    private let processor: EnvelopeProcessor

    init() throws {
        ann = try Account("ann")
        bob = try Account("bob")
        let server = IdentityKeyPair.generate()
        let serverCertificate = try ServerCertificate(keyId: 1, publicKey: server.publicKey, trustRoot: trustRoot.privateKey)
        certificate = try SenderCertificate(
            sender: SealedSenderAddress(e164: "ann_name", uuidString: "ann", deviceId: 1),
            publicKey: ann.credentials.identity.publicKey,
            expiration: UInt64(Date().timeIntervalSince1970 * 1000) + 86_400_000,
            signerCertificate: serverCertificate, signerKey: server.privateKey
        ).serialize()
        let keys = try bob.engine.generatePreKeyPublication(signedPreKeyId: 1, kyberPreKeyId: 1, oneTimePreKeyIds: 1..<2)
        try ann.engine.processPeerBundle(PeerPreKeyBundle(
            deviceId: 1, registrationId: keys.registrationId, identityKey: keys.identityKey,
            signedPreKey: keys.signedPreKey, kyberPreKey: keys.kyberPreKey, oneTimePreKey: keys.oneTimePreKeys.first
        ), from: bob.engine.localAddress)
        processor = EnvelopeProcessor(storage: bob.storage, engine: bob.engine, ownAccountId: "bob",
                                      sealedSenderTrustRoot: trustRoot.publicKey.serialize())
    }

    /// What Ann's phone sends for `content`: encrypted afresh each time, with
    /// the post-quantum layer, as the app does on either route.
    func sealed(_ content: Relay_Content_Content) throws -> Data {
        let key = try EnvelopeKeys(storage: bob.storage).current()
        let sealed = try ann.engine.sealedEncrypt(ContentPadding.pad(content.serializedData()),
                                                  for: bob.engine.localAddress, senderCertificate: certificate)
        return try PQEnvelope.seal(sealed, toPublicKey: key.publicKey, keyId: key.keyId)
    }

    @discardableResult
    func overBluetooth(_ content: Relay_Content_Content) throws -> ProcessedEnvelope {
        try processor.process(IncomingEnvelope(nearbySealed: sealed(content)))
    }

    @discardableResult
    func throughRelay(_ content: Relay_Content_Content) throws -> ProcessedEnvelope {
        var envelope = Relay_V1_Envelope()
        envelope.id = UUID().uuidString
        envelope.type = .message
        envelope.content = try sealed(content)
        envelope.serverTimestamp = Int64(Date().timeIntervalSince1970 * 1000)
        return try processor.process(#require(IncomingEnvelope(serializedEnvelope: envelope.serializedData())))
    }

    func messages() throws -> [StoredMessage] {
        try bob.storage.messages.messages(in: bob.storage.messages.conversation(withPeer: "ann"))
    }
}

private func text(_ body: String, at timestamp: Int64) -> Relay_Content_Content {
    var content = Relay_Content_Content()
    content.text.body = body
    content.text.timestamp = timestamp
    content.senderAccountID = "ann"
    return content
}

private func edit(_ body: String, of target: Int64, at timestamp: Int64) -> Relay_Content_Content {
    var content = Relay_Content_Content()
    content.edit.targetTimestamp = target
    content.edit.newBody = body
    content.edit.timestamp = timestamp
    return content
}

private func reaction(_ emoji: String, on target: Int64, remove: Bool = false, at timestamp: Int64) -> Relay_Content_Content {
    var content = Relay_Content_Content()
    content.reaction.emoji = emoji
    content.reaction.targetAuthor = "ann"
    content.reaction.targetTimestamp = target
    content.reaction.remove = remove
    content.reaction.timestamp = timestamp
    return content
}

struct NearbyDeliveryTests {
    private let now = Int64(Date().timeIntervalSince1970 * 1000)

    @Test func bluetoothMessageIsStoredAndConfirmed() throws {
        let chat = try Chat()
        let result = try chat.overBluetooth(text("hi", at: now))
        #expect(result.outcome == .stored && result.peerAccount == "ann")
        #expect(result.sideEffects.deliveryReceiptTimestamp == now)
        #expect(try chat.messages().map(\.body) == ["hi"])
    }

    @Test func exactCopyIsADuplicate() throws {
        let chat = try Chat()
        let data = try chat.sealed(text("hi", at: now))
        #expect(IncomingEnvelope(nearbySealed: data).id == IncomingEnvelope(nearbySealed: data).id)
        #expect(IncomingEnvelope(nearbySealed: data).id != IncomingEnvelope(nearbySealed: data + [0]).id)
    }

    @Test(arguments: [true, false])
    func bothRoutesShowOneMessage(bluetoothFirst: Bool) throws {
        let chat = try Chat()
        let content = text("hi", at: now)
        if bluetoothFirst { try chat.overBluetooth(content) } else { try chat.throughRelay(content) }
        let second = try bluetoothFirst ? chat.throughRelay(content) : chat.overBluetooth(content)
        #expect(second.outcome == .duplicate && second.notification == nil)
        // Confirmed again, in case the first confirmation was lost.
        #expect(second.sideEffects.deliveryReceiptTimestamp == now)
        #expect(try chat.messages().count == 1)
    }

    /// The relay's copy still has the first wording.
    @Test func relayCopyAfterAnEditIsNotANewMessage() throws {
        let chat = try Chat()
        try chat.overBluetooth(text("teh", at: now))
        try chat.overBluetooth(edit("the", of: now, at: now + 1))
        #expect(try chat.throughRelay(text("teh", at: now)).outcome == .duplicate)
        #expect(try chat.messages().map(\.body) == ["the"])
    }

    @Test func relayCopyOfADeletedMessageDoesNotBringItBack() throws {
        let chat = try Chat()
        try chat.overBluetooth(text("secret", at: now))
        try chat.bob.storage.messages.deleteMessage(id: chat.messages()[0].id)
        #expect(try chat.throughRelay(text("secret", at: now)).outcome == .duplicate)
        #expect(try chat.messages().isEmpty)
    }

    @Test func olderEditArrivingLateChangesNothing() throws {
        let chat = try Chat()
        try chat.overBluetooth(text("one", at: now))
        try chat.overBluetooth(edit("three", of: now, at: now + 20))
        #expect(try chat.throughRelay(edit("two", of: now, at: now + 10)).outcome == .duplicate)
        #expect(try chat.messages().map(\.body) == ["three"])
        try chat.throughRelay(edit("four", of: now, at: now + 30))
        #expect(try chat.messages().map(\.body) == ["four"])
        // Older clients send no time; theirs apply as they come.
        try chat.throughRelay(edit("five", of: now, at: 0))
        #expect(try chat.messages().map(\.body) == ["five"])
    }

    @Test func removedReactionDoesNotComeBack() throws {
        let chat = try Chat()
        try chat.overBluetooth(text("hi", at: now))
        try chat.overBluetooth(reaction("👍", on: now, remove: true, at: now + 20))
        try chat.throughRelay(reaction("👍", on: now, at: now + 10))
        #expect(try chat.messages()[0].reactions.isEmpty)
        try chat.throughRelay(reaction("🎉", on: now, at: now + 30))
        #expect(try chat.messages()[0].reactions.map(\.emoji) == ["🎉"])
    }

    @Test func differentTextsAreBothShown() throws {
        let chat = try Chat()
        try chat.overBluetooth(text("a", at: now))
        try chat.throughRelay(text("a", at: now + 1))
        #expect(try chat.messages().count == 2)
    }

    /// Both ends work out the same secret, and nobody else does.
    @Test func contactsAgreeOnASecret() throws {
        let ann = try Account("ann"), bob = try Account("bob"), eve = try Account("eve")
        let a = try ann.engine.identityAgreement(with: bob.engine.identityKey())
        #expect(try a == bob.engine.identityAgreement(with: ann.engine.identityKey()))
        #expect(try a != eve.engine.identityAgreement(with: ann.engine.identityKey()))
    }
}
