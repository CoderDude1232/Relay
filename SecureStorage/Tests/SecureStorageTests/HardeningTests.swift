//
//  HardeningTests.swift
//  SecureStorageTests
//
//  Cross-thread transaction atomicity, concurrent schema migration,
//  per-account identity trust for new device ids, and system lines never
//  counting as unread.
//

import CryptoCore
import Foundation
import LibSignalClient
import Testing

@testable import SecureStorage

private final class Credentials: IdentityCredentialProviding {
    let identity = IdentityKeyPair.generate()
    func identityKeyPair() throws -> IdentityKeyPair { identity }
    func registrationId() throws -> UInt32 { 42 }
}

private func tempPath() -> String {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("relay-hardening-\(UUID().uuidString).db").path
}

private func kvCount(_ db: Database, prefix: String = "") throws -> Int64 {
    try db.query("SELECT count(*) FROM kv WHERE key LIKE ?", [.text(prefix + "%")]).first?.first?.int64 ?? -1
}

/// Collects errors thrown on worker threads.
private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var errors: [Error] = []
    func append(_ error: Error) { lock.lock(); errors.append(error); lock.unlock() }
}

struct TransactionConcurrencyTests {
    @Test func concurrentTransactionsAndStatementsNeverInterleave() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let db = storage.database
        let box = ErrorBox()
        let workers = 8
        let iterations = 40

        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for i in 0..<iterations {
                do {
                    if worker % 2 == 0 {
                        try db.transaction {
                            let before = try kvCount(db)
                            try db.run("INSERT INTO kv (key, value) VALUES (?, x'01')", [.text("t-\(worker)-\(i)-a")])
                            usleep(100) // let other threads in
                            try db.run("INSERT INTO kv (key, value) VALUES (?, x'01')", [.text("t-\(worker)-\(i)-b")])
                            let after = try kvCount(db)
                            // Nothing from another thread may land inside our transaction.
                            if after != before + 2 {
                                box.append(StorageError.openFailed("interleaved: \(before) -> \(after)"))
                            }
                        }
                    } else {
                        try db.run("INSERT INTO kv (key, value) VALUES (?, x'02')", [.text("p-\(worker)-\(i)")])
                    }
                } catch {
                    box.append(error)
                }
            }
        }

        #expect(box.errors.isEmpty, "errors: \(box.errors)")
        #expect(try kvCount(db, prefix: "t-") == Int64(workers / 2 * iterations * 2))
        #expect(try kvCount(db, prefix: "p-") == Int64(workers / 2 * iterations))
    }

    @Test func rollbackDoesNotDiscardOtherThreadsWrites() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let db = storage.database
        let started = DispatchSemaphore(value: 0)
        let plainDone = DispatchSemaphore(value: 0)
        let box = ErrorBox()

        DispatchQueue.global().async {
            do {
                try db.transaction {
                    try db.run("INSERT INTO kv (key, value) VALUES ('doomed', x'00')")
                    started.signal()
                    usleep(50_000) // the other thread's write is now waiting on us
                    throw StorageError.recordNotFound("abort")
                }
            } catch StorageError.recordNotFound {
                // expected
            } catch {
                box.append(error)
            }
        }
        started.wait()
        DispatchQueue.global().async {
            do {
                try db.run("INSERT INTO kv (key, value) VALUES ('survivor', x'00')")
            } catch {
                box.append(error)
            }
            plainDone.signal()
        }
        plainDone.wait()

        #expect(box.errors.isEmpty, "errors: \(box.errors)")
        #expect(try kvCount(db, prefix: "doomed") == 0)
        #expect(try kvCount(db, prefix: "survivor") == 1)
    }

    @Test func nestedTransactionsUseSavepoints() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let db = storage.database

        try db.transaction {
            try db.run("INSERT INTO kv (key, value) VALUES ('outer', x'00')")
            // A failing nested transaction rolls back only its own work.
            _ = try? db.transaction {
                try db.run("INSERT INTO kv (key, value) VALUES ('inner-failed', x'00')")
                throw StorageError.recordNotFound("inner")
            }
            // A succeeding nested transaction is kept.
            try db.transaction {
                try db.run("INSERT INTO kv (key, value) VALUES ('inner-ok', x'00')")
            }
        }
        #expect(try kvCount(db, prefix: "outer") == 1)
        #expect(try kvCount(db, prefix: "inner-failed") == 0)
        #expect(try kvCount(db, prefix: "inner-ok") == 1)

        // A failing outer transaction rolls back everything, nested included.
        _ = try? db.transaction {
            try db.transaction {
                try db.run("INSERT INTO kv (key, value) VALUES ('gone', x'00')")
            }
            throw StorageError.recordNotFound("outer")
        }
        #expect(try kvCount(db, prefix: "gone") == 0)
        // The connection still works for a new top-level transaction.
        try db.transaction { try db.run("INSERT INTO kv (key, value) VALUES ('after', x'00')") }
        #expect(try kvCount(db, prefix: "after") == 1)
    }
}

struct MigrationTests {
    @Test func migrateIsIdempotent() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let version = try Schema.userVersion(storage.database)
        #expect(version >= 22)
        try Schema.migrate(storage.database)
        try Schema.migrate(storage.database)
        #expect(try Schema.userVersion(storage.database) == version)
    }

    @Test func concurrentMigrationFromTwoConnectionsSucceeds() throws {
        // The app and the NSE opening the same file after an update: separate
        // connections migrating at the same time.
        for _ in 0..<5 {
            let path = tempPath()
            let key = DatabaseKey.random()
            // Create the file first so both connections key the same DB.
            _ = try Database(path: path, key: key)

            let connections = try (0..<3).map { _ in try Database(path: path, key: key) }
            let box = ErrorBox()
            DispatchQueue.concurrentPerform(iterations: connections.count) { index in
                do {
                    try Schema.migrate(connections[index])
                } catch {
                    box.append(error)
                }
            }
            #expect(box.errors.isEmpty, "errors: \(box.errors)")
            let versions = try connections.map { try Schema.userVersion($0) }
            #expect(Set(versions).count == 1)
            #expect(versions[0] >= 22)
        }
    }

    @Test func secondProcessReopeningAfterPartialMigrationSkipsAppliedSteps() throws {
        // One connection fully migrates; another that read the old version earlier
        // must not re-run steps such as an ALTER TABLE ADD COLUMN.
        let path = tempPath()
        let key = DatabaseKey.random()
        let early = try Database(path: path, key: key)
        let late = try Database(path: path, key: key)
        try Schema.migrate(early)
        try Schema.migrate(late)
        #expect(try Schema.userVersion(late) == Schema.userVersion(early))
        _ = try SecureStore(path: path, key: key, credentials: Credentials())
    }
}

struct IdentityTrustTests {
    @Test func newDeviceTrustedOnlyWithKnownAccountKey() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let store = storage.signalStore
        let context = NullContext()
        let accountKey = IdentityKeyPair.generate().identityKey
        let rogueKey = IdentityKeyPair.generate().identityKey
        let device1 = try ProtocolAddress(name: "peer", deviceId: 1)
        let device2 = try ProtocolAddress(name: "peer", deviceId: 2)
        let device3 = try ProtocolAddress(name: "peer", deviceId: 3)

        // Completely unknown account: TOFU.
        #expect(try store.isTrustedIdentity(accountKey, for: device1, direction: .sending, context: context))
        #expect(try store.saveIdentity(accountKey, for: device1, context: context) == .newOrUnchanged)

        // New device presenting the shared account key: trusted.
        #expect(try store.isTrustedIdentity(accountKey, for: device2, direction: .sending, context: context))
        #expect(try store.isTrustedIdentity(accountKey, for: device2, direction: .receiving, context: context))
        #expect(try store.saveIdentity(accountKey, for: device2, context: context) == .newOrUnchanged)

        // New device presenting a different key: untrusted in both directions,
        // like a changed key.
        #expect(try !store.isTrustedIdentity(rogueKey, for: device3, direction: .sending, context: context))
        #expect(try !store.isTrustedIdentity(rogueKey, for: device3, direction: .sending, context: context))
        // Receiving from an unfamiliar contact key is allowed and surfaced as a
        // safety-number change; sending to it stays blocked.
        #expect(try store.isTrustedIdentity(rogueKey, for: device3, direction: .receiving, context: context))
        // Saving it (explicit acceptance) reports a replacement...
        #expect(try store.saveIdentity(rogueKey, for: device3, context: context) == .replacedExisting)
        // ...after which that device is trusted with that key, and the account
        // has two distinct keys for the app's acknowledgement check.
        #expect(try store.isTrustedIdentity(rogueKey, for: device3, direction: .sending, context: context))
        #expect(try store.identityKeys(address: "peer") == [accountKey.serialize(), rogueKey.serialize()])

        // A different, unrelated account is still TOFU.
        let other = try ProtocolAddress(name: "other", deviceId: 5)
        #expect(try store.isTrustedIdentity(rogueKey, for: other, direction: .sending, context: context))
    }

    @Test func signInOnNewDeviceReplacesOldIdentity() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let store = storage.signalStore
        let context = NullContext()
        let oldKey = IdentityKeyPair.generate().identityKey
        let newKey = IdentityKeyPair.generate().identityKey

        // Verified on device 1, then the peer signs in again as device 4.
        _ = try store.saveIdentity(oldKey, for: try .init(name: "peer", deviceId: 1), context: context)
        try store.setVerified(true, address: "peer")
        #expect(try store.saveIdentity(newKey, for: try .init(name: "peer", deviceId: 4), context: context) == .replacedExisting)
        #expect(try store.identityKeys(address: "peer").count == 2)
        #expect(try store.newestIdentityDeviceId(address: "peer") == 4)

        // The server now lists only device 4: the old key goes, and the change
        // still needs re-verifying.
        try store.pruneIdentities(address: "peer", keepingDeviceIds: [4])
        #expect(try store.identityKeys(address: "peer") == [newKey.serialize()])
        #expect(try store.verificationState(address: "peer") == .changed)

        // An empty device list never wipes what's known.
        try store.pruneIdentities(address: "peer", keepingDeviceIds: [])
        #expect(try store.identityKeys(address: "peer").count == 1)
    }

    @Test func newDeviceVerificationSemantics() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let store = storage.signalStore
        let context = NullContext()
        let accountKey = IdentityKeyPair.generate().identityKey
        let rogueKey = IdentityKeyPair.generate().identityKey

        _ = try store.saveIdentity(accountKey, for: try .init(name: "peer", deviceId: 1), context: context)
        try store.setVerified(true, address: "peer")
        #expect(try store.verificationState(address: "peer") == .verified)

        // A linked device with the same (verified) key stays verified.
        _ = try store.saveIdentity(accountKey, for: try .init(name: "peer", deviceId: 2), context: context)
        #expect(try store.verificationState(address: "peer") == .verified)

        // A new device with a different key surfaces as a safety-number change.
        _ = try store.saveIdentity(rogueKey, for: try .init(name: "peer", deviceId: 3), context: context)
        #expect(try store.verificationState(address: "peer") == .changed)
        #expect(try !store.isVerified(address: "peer"))

        // A changed key on an existing device still resets verified.
        try store.setVerified(true, address: "peer")
        #expect(try store.verificationState(address: "peer") == .verified)
        #expect(try store.saveIdentity(rogueKey, for: try .init(name: "peer", deviceId: 1), context: context) == .replacedExisting)
        #expect(try store.verificationState(address: "peer") == .changed)
    }

    @Test func newDeviceOfUnverifiedPeerIsUnverified() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let store = storage.signalStore
        let context = NullContext()
        let accountKey = IdentityKeyPair.generate().identityKey
        _ = try store.saveIdentity(accountKey, for: try .init(name: "peer", deviceId: 1), context: context)
        _ = try store.saveIdentity(accountKey, for: try .init(name: "peer", deviceId: 2), context: context)
        #expect(try store.verificationState(address: "peer") == .unverified)
        #expect(try store.identityKeys(address: "peer") == [accountKey.serialize()])
    }
}

struct SystemLineUnreadTests {
    @Test func systemLinesNeverCountAsUnread() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let store = storage.messages
        let convo = try store.conversation(withPeer: "bob")

        try store.insertMessage(
            id: "sys-1", conversationId: convo, isOutgoing: false,
            body: "Missed call", timestamp: 1000, status: .received,
            senderAccount: MessageStore.systemSender
        )
        #expect(try store.conversations().first?.unreadCount == 0)

        try store.insertMessage(
            id: "in-1", conversationId: convo, isOutgoing: false,
            body: "hi", timestamp: 2000, status: .received
        )
        try store.insertMessage(
            id: "sys-2", conversationId: convo, isOutgoing: false,
            body: "Safety number changed", timestamp: 3000, status: .received,
            senderAccount: MessageStore.systemSender
        )
        #expect(try store.conversations().first?.unreadCount == 1)

        try store.markConversationRead(convo)
        #expect(try store.conversations().first?.unreadCount == 0)

        // "Mark unread" targets the latest real incoming message, so there is
        // exactly one unread even when a system line is newer.
        try store.markConversationUnread(convo)
        #expect(try store.conversations().first?.unreadCount == 1)
    }
}

struct OwnAccountAndGroupGuardTests {
    @Test func ownAccountDevicesMustCarryOurIdentityKey() throws {
        let credentials = Credentials()
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: credentials)
        _ = try storage.makeCryptoEngine(accountId: "me", deviceId: 1)
        let store = storage.signalStore
        let context = NullContext()
        let otherOwnDevice = try ProtocolAddress(name: "me", deviceId: 2)

        // No TOFU for our own account: only our own key passes.
        let rogue = IdentityKeyPair.generate().identityKey
        #expect(try !store.isTrustedIdentity(rogue, for: otherOwnDevice, direction: .sending, context: context))
        #expect(try !store.isTrustedIdentity(rogue, for: otherOwnDevice, direction: .receiving, context: context))
        #expect(try store.isTrustedIdentity(
            credentials.identity.identityKey, for: otherOwnDevice, direction: .receiving, context: context))
    }

    @Test func groupCannotTakeOverAOneToOneConversation() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let messages = storage.messages
        _ = try messages.conversation(withPeer: "bob")

        #expect(throws: StorageError.self) {
            try messages.upsertGroup(
                id: "bob", name: "Hijack", distributionId: UUID().uuidString,
                revision: 1, members: ["bob", "mallory"]
            )
        }
        #expect(try messages.group(id: "bob") == nil)
        #expect(try messages.conversations().first { $0.peerAccount == "bob" }?.isGroup == false)

        // A real group id still works.
        let groupId = UUID().uuidString
        try messages.upsertGroup(
            id: groupId, name: "Friends", distributionId: UUID().uuidString,
            revision: 1, members: ["bob", "me"]
        )
        #expect(try messages.group(id: groupId)?.members.sorted() == ["bob", "me"])
    }

    /// A replayed backup from before Mallory was removed must not bring her back.
    @Test func restoredGroupNeverRollsBack() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let messages = storage.messages
        let groupId = UUID().uuidString
        let oldDistribution = UUID().uuidString
        let newDistribution = UUID().uuidString

        try messages.upsertGroup(id: groupId, name: "Friends", distributionId: oldDistribution,
                                 revision: 5, members: ["me", "bob", "mallory"], admins: ["me", "mallory"])
        // Mallory removed: new revision and sender-key epoch.
        try messages.upsertGroup(id: groupId, name: "Friends", distributionId: newDistribution,
                                 revision: 6, members: ["me", "bob"], admins: ["me"])

        // The revision-5 copy comes back from a restore, and so does a same-revision copy.
        #expect(try !messages.upsertGroup(id: groupId, name: "Friends", distributionId: oldDistribution,
                                          revision: 5, members: ["me", "bob", "mallory"],
                                          admins: ["me", "mallory"], onlyIfNewer: true))
        #expect(try !messages.upsertGroup(id: groupId, name: "Friends", distributionId: oldDistribution,
                                          revision: 6, members: ["me", "bob", "mallory"],
                                          admins: ["me", "mallory"], onlyIfNewer: true))
        let group = try #require(try messages.group(id: groupId))
        #expect(group.revision == 6)
        #expect(group.distributionId == newDistribution)
        #expect(group.members.sorted() == ["bob", "me"])
        #expect(group.admins == ["me"])

        // A newer copy, or a group not yet here, still restores.
        #expect(try messages.upsertGroup(id: groupId, name: "Friends", distributionId: newDistribution,
                                         revision: 7, members: ["me", "bob", "carol"], onlyIfNewer: true))
        #expect(try messages.group(id: groupId)?.members.sorted() == ["bob", "carol", "me"])
        let other = UUID().uuidString
        #expect(try messages.upsertGroup(id: other, name: "New", distributionId: UUID().uuidString,
                                         revision: 3, members: ["me", "bob"], onlyIfNewer: true))
        #expect(try messages.group(id: other)?.revision == 3)
    }
}

struct MessageRequestTests {
    @Test func strangersStartRequestsAndAcceptingClearsThem() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let messages = storage.messages

        // A chat we start is accepted; a stranger's first message makes a request.
        let mine = try messages.conversation(withPeer: "friend")
        let theirs = try messages.conversation(withPeer: "stranger", accepted: false)
        #expect(try !messages.isMessageRequest(peer: "friend"))
        #expect(try messages.isMessageRequest(peer: "stranger"))
        #expect(try !messages.isMessageRequest(peer: "nobody"))

        // An incoming message in an existing chat never turns it into a request.
        #expect(try messages.conversation(withPeer: "friend", accepted: false) == mine)
        #expect(try !messages.isMessageRequest(peer: "friend"))

        let listed = try messages.conversations()
        #expect(listed.first { $0.id == theirs }?.isRequest == true)
        #expect(listed.first { $0.id == mine }?.isRequest == false)

        try messages.setConversationAccepted(theirs, accepted: true)
        #expect(try !messages.isMessageRequest(peer: "stranger"))
    }
}

struct RekeyConversationTests {
    /// The local Relay chat moves to the Relay Team account with its notices,
    /// or joins the team's chat if a message from the team made one first.
    @Test func movesOrMergesTheChat() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let messages = storage.messages
        let local = try messages.conversation(withPeer: "relay.official", username: "relay")
        try messages.insertMessage(id: "n1", conversationId: local, isOutgoing: false, body: "notice",
                                   timestamp: 1, status: .received, senderAccount: "relay.official")
        #expect(try messages.rekeyConversation(fromPeer: "relay.official", toPeer: "team") == local)
        #expect(try messages.conversation(withPeer: "team") == local)
        #expect(try messages.messages(in: local).map(\.senderAccount) == ["team"])
        #expect(try messages.rekeyConversation(fromPeer: "relay.official", toPeer: "team") == nil)

        // A team message arrived first (a request), then the local chat joins it.
        let storage2 = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let m2 = storage2.messages
        let old = try m2.conversation(withPeer: "relay.official")
        try m2.insertMessage(id: "n2", conversationId: old, isOutgoing: false, body: "notice",
                             timestamp: 1, status: .received, senderAccount: "relay.official")
        let team = try m2.conversation(withPeer: "team", accepted: true)
        try m2.insertMessage(id: "t1", conversationId: team, isOutgoing: false, body: "hi",
                             timestamp: 2, status: .received, senderAccount: "team")
        #expect(try m2.rekeyConversation(fromPeer: "relay.official", toPeer: "team") == team)
        #expect(try m2.messages(in: team).map(\.id).sorted() == ["n2", "t1"])
        #expect(try m2.conversations().count == 1)
    }
}

struct OrderingAndSearchTests {
    @Test func olderPollVoteNeverReplacesNewer() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let store = storage.messages
        let convo = try store.conversation(withPeer: "bob")
        try store.upsertPollVote(conversationId: convo, pollAuthor: "bob", pollTimestamp: 1,
                                 voterAccount: "carol", selectedOptions: [2], votedAt: 200)
        try store.upsertPollVote(conversationId: convo, pollAuthor: "bob", pollTimestamp: 1,
                                 voterAccount: "carol", selectedOptions: [0], votedAt: 100)
        #expect(try store.pollVotes(conversationId: convo, pollAuthor: "bob", pollTimestamp: 1).map(\.selectedOptions) == [[2]])
        try store.upsertPollVote(conversationId: convo, pollAuthor: "bob", pollTimestamp: 1,
                                 voterAccount: "carol", selectedOptions: [1], votedAt: 300)
        #expect(try store.pollVotes(conversationId: convo, pollAuthor: "bob", pollTimestamp: 1).map(\.selectedOptions) == [[1]])
    }

    @Test func olderProfileNeverReplacesNewer() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let store = storage.messages
        try store.upsertProfile(account: "bob", displayName: "New", avatarId: nil, avatarData: nil,
                                revision: 6, status: nil, bio: nil, linksJSON: nil)
        try store.upsertProfile(account: "bob", displayName: "Old", avatarId: nil, avatarData: nil,
                                revision: 5, status: nil, bio: nil, linksJSON: nil)
        #expect(try store.peerProfile(account: "bob")?.displayName == "New")
    }

    @Test func searchTreatsWildcardsLiterally() throws {
        let storage = try SecureStore(path: tempPath(), key: .random(), credentials: Credentials())
        let store = storage.messages
        let convo = try store.conversation(withPeer: "bob")
        try store.insertMessage(id: "a", conversationId: convo, isOutgoing: false,
                                body: "50% off", timestamp: 1, status: .received)
        try store.insertMessage(id: "b", conversationId: convo, isOutgoing: false,
                                body: "500 offers", timestamp: 2, status: .received)
        try store.insertMessage(id: "c", conversationId: convo, isOutgoing: false,
                                body: "a relay locks up", timestamp: 3, status: .received)
        #expect(try store.searchMessages(query: "50%").map(\.messageId) == ["a"])
        #expect(try store.searchMessages(query: "_").isEmpty)
        // Ordinary text isn't previewed as a location.
        #expect(try store.conversations().first?.lastMessageBody == "a relay locks up")
    }
}
