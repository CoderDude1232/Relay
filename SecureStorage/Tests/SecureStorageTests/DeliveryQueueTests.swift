//
//  DeliveryQueueTests.swift
//  SecureStorageTests
//

import Foundation
import LibSignalClient
import Testing

@testable import SecureStorage

private final class NoCredentials: IdentityCredentialProviding {
    let identity = IdentityKeyPair.generate()
    func identityKeyPair() throws -> IdentityKeyPair { identity }
    func registrationId() throws -> UInt32 { 1 }
}

struct DeliveryQueueTests {
    private let path = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString).db").path
    private let key = DatabaseKey.random()

    private func open() throws -> SecureStore { try SecureStore(path: path, key: key, credentials: NoCredentials()) }

    private func item(_ id: String, to peer: String = "ann", kind: DeliveryQueue.Kind = .text, at created: Int64 = 1_000) -> DeliveryQueue.Item {
        .init(id: id, peer: peer, kind: kind, messageId: kind == .text ? id : nil, content: Data(id.utf8),
              clientTimestamp: 5, createdAt: created)
    }

    private func addMessage(_ id: String, _ store: SecureStore) throws {
        let chat = try store.messages.conversation(withPeer: "ann")
        try store.messages.insertMessage(id: id, conversationId: chat, isOutgoing: true, body: id, timestamp: 5, status: .sending)
    }

    @Test func keepsOrderAcrossLaunches() throws {
        do {
            let queue = try open().deliveryQueue
            for id in ["1", "2"] { try queue.add(item(id)) }
            try queue.add(item("x", to: "bob"))
            try queue.add(item("3", kind: .control))
        }
        let queue = try open().deliveryQueue
        #expect(try queue.items(for: "ann").map(\.id) == ["1", "2", "3"])
        #expect(try queue.items(for: "ann").first == item("1"))
        #expect(try queue.peers() == ["ann", "bob"])
        try queue.remove(id: "1")
        #expect(try queue.items(for: "ann").map(\.id) == ["2", "3"])
    }

    @Test func addingAgainKeepsItsPlace() throws {
        let queue = try open().deliveryQueue
        for id in ["1", "2"] { try queue.add(item(id)) }
        var again = item("1")
        again.skipDevice = 3
        try queue.add(again)
        #expect(try queue.items(for: "ann").map(\.id) == ["1", "2"])
        #expect(try queue.items(for: "ann").first?.skipDevice == 3)
    }

    /// A text that's gone from the chat is never sent.
    @Test func deletedOrUnsentTextLeavesTheQueue() throws {
        let store = try open()
        for id in ["1", "2", "3"] {
            try addMessage(id, store)
            try store.deliveryQueue.add(item(id))
        }
        try store.messages.deleteMessage(id: "1")
        try store.messages.markDeleted(id: "2")
        #expect(try store.deliveryQueue.items(for: "ann").map(\.id) == ["3"])
    }

    @Test func expiresOldEntries() throws {
        let queue = try open().deliveryQueue
        try queue.add(item("old", at: 1_000))
        try queue.add(item("new", at: 3_000))
        #expect(try queue.expire(before: Date(timeIntervalSince1970: 2)).map(\.id) == ["old"])
        #expect(try queue.items(for: "ann").map(\.id) == ["new"])
    }

    @Test func bluetoothMarkGoesWithTheMessage() throws {
        let store = try open()
        try addMessage("1", store)
        let chat = try store.messages.conversation(withPeer: "ann")
        try store.messages.markNearby(messageId: "1")
        try store.messages.markNearby(messageId: "1")
        #expect(try store.messages.nearbyMessageIds(in: chat) == ["1"])
        try store.messages.deleteMessage(id: "1")
        #expect(try store.database.query("SELECT COUNT(*) FROM nearby_messages").first?.first?.int64 == 0)
    }

    @Test func unconfirmedTextsAreTheRelaysAndNotDelivered() throws {
        let store = try open()
        let chat = try store.messages.conversation(withPeer: "ann")
        for (id, at, status) in [("late", 50, MessageStatus.sent), ("old", 1, .sent), ("read", 40, .read), ("failed", 41, .failed), ("sent", 30, .sent)] {
            try store.messages.insertMessage(id: id, conversationId: chat, isOutgoing: true, body: id, timestamp: Int64(at), status: status)
        }
        #expect(try store.messages.unconfirmedTexts(in: chat, since: 10) == ["sent", "late"])
    }

    @Test func onlyNewerChangesApply() throws {
        let store = try open().messages
        #expect(try store.isNewestChange(key: "k", changedAt: 10))
        #expect(try !store.isNewestChange(key: "k", changedAt: 10))
        #expect(try !store.isNewestChange(key: "k", changedAt: 9))
        #expect(try store.isNewestChange(key: "k", changedAt: 11))
        #expect(try store.isNewestChange(key: "other", changedAt: 1))
        // No time given (older clients): always applies.
        #expect(try store.isNewestChange(key: "k", changedAt: 0))
    }
}
