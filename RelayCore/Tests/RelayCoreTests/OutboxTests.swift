//
//  OutboxTests.swift
//  RelayCoreTests
//
//  The Outbox through its interface, against an in-memory relay.
//

import Foundation
import RelayKit
import Testing
import RelayCore

@MainActor
struct OutboxTests {
    private let now = Int64(Date().timeIntervalSince1970 * 1000)

    @Test func plainSendSucceeds() async throws {
        let h = Harness()
        h.addPeer("bob", [(1, "b1")])

        try await h.outbox.sendMessage(id: "m1", timestamp: now) { (text("hi", at: now), .peer("bob")) }

        let delivered = h.relay.texts(to: "b1")
        #expect(delivered.map(\.text.body) == ["hi"])
        #expect(h.relay.deliveries.first?.policy.noPush == false)
        #expect(h.outbox.pendingMessageIds.isEmpty)
    }

    @Test func droppedConnectionResendsOnceAndReceiverDropsTheDuplicate() async throws {
        let h = Harness()
        h.addPeer("bob", [(1, "b1"), (2, "b2")])
        // Device 1 gets it, then the connection drops before device 2.
        h.relay.dropConnectionOnAttempt = 2
        let build = { (text("hi", at: self.now), OutboxRecipient.peer("bob")) }

        await #expect(throws: URLError.self) {
            try await h.outbox.sendMessage(id: "m1", timestamp: now, build: build)
        }
        #expect(h.outbox.pendingMessageIds == ["m1"])

        h.messages.states["m1"] = OutgoingMessageState(timestamp: now, status: .failed)
        h.messages.resend = { id in
            try? await h.outbox.sendMessage(id: id, timestamp: self.now, build: build)
            h.messages.states[id] = OutgoingMessageState(timestamp: self.now, status: .sent)
        }
        await h.outbox.resendPending()
        await h.outbox.resendPending()

        #expect(h.messages.resent == ["m1"])
        #expect(h.outbox.pendingMessageIds.isEmpty)
        // Device 1 got it twice on the wire but keeps one.
        #expect(h.relay.texts(to: "b1").count == 2)
        #expect(h.relay.stored(on: DeviceAddress(account: "bob", deviceId: 1)).count == 1)
        #expect(h.relay.stored(on: DeviceAddress(account: "bob", deviceId: 2)).count == 1)
    }

    @Test func refusedSendIsNotResent() async throws {
        let h = Harness()
        h.addPeer("bob", [(1, "b1")])
        h.sessions.unacknowledged = ["bob"]

        await #expect(throws: FakeSessions.IdentityChanged.self) {
            try await h.outbox.sendMessage(id: "m1", timestamp: now) { (text("hi", at: now), .peer("bob")) }
        }
        #expect(h.outbox.pendingMessageIds.isEmpty)
        #expect(h.relay.deliveries.isEmpty)
    }

    @Test func deviceMismatchRefetchesBundlesAndCoversEveryDevice() async throws {
        let h = Harness()
        h.addPeer("bob", [(1, "b1"), (2, "b2-new")])
        // This device still has device 2's old mailbox, which the relay refuses.
        h.sessions.known["bob"] = [
            OutboxDevice(id: 1, mailboxId: "b1", registrationId: 1),
            OutboxDevice(id: 2, mailboxId: "b2-old", registrationId: 1),
        ]

        try await h.outbox.send(text("hi", at: now), .message, to: .peer("bob"), timestamp: now)

        #expect(h.sessions.refreshes == ["bob"])
        #expect(Set(h.relay.deliveries.map(\.device.deviceId)) == [1, 2])
        #expect(h.relay.texts(to: "b1").count == 1)
        #expect(h.relay.texts(to: "b2-new").count == 1)
    }

    @Test func groupMemberWithRotatedDeviceStillGetsTheMessage() async throws {
        let h = Harness()
        h.addPeer("bob", [(1, "b1")])
        h.addPeer("carol", [(1, "c1-new")])
        h.sessions.known["carol"] = [OutboxDevice(id: 1, mailboxId: "c1-old", registrationId: 1)]
        let group = OutboxGroup(id: "g", members: ["alice", "bob", "carol"], distributionId: UUID().uuidString)

        try await h.outbox.sendMessage(id: "m1", timestamp: now) { (text("hi all", at: now), .group(group)) }

        #expect(h.relay.texts(to: "b1").count == 1)
        #expect(h.relay.stored(on: DeviceAddress(account: "carol", deviceId: 1)).count == 1)
        #expect(h.outbox.pendingMessageIds.isEmpty)
    }

    @Test func noPushKindsNeverWakeTheRecipient() async throws {
        let h = Harness()
        h.addPeer("bob", [(1, "b1")])
        h.addPeer("alice", [(2, "a2")])

        try await h.outbox.send(text("moved", at: now), .quietUpdate, to: .peer("bob"), timestamp: now)
        try await h.outbox.send(Relay_Content_Content(), .receipt, to: .peer("bob"), timestamp: now)
        try await h.outbox.send(text("copy", at: now), .message, to: .ownDevices(syncRecipient: "bob"), timestamp: now)
        await h.outbox.waitForSyncCopies()

        #expect(h.relay.deliveries.count == 3)
        for delivery in h.relay.deliveries {
            #expect(delivery.policy.noPush || delivery.policy.silent)
        }
        #expect(h.relay.texts(to: "a2").first?.syncRecipient == "bob")
        #expect(OutgoingKind.message.policy(for: .peer("bob")).noPush == false)
        #expect(OutgoingKind.callSignal(.ice).policy(for: .peer("bob")).noPush)
        #expect(OutgoingKind.callSignal(.hangup).policy(for: .peer("bob")).noPush == false)
    }

    @Test func queueSurvivesRestart() async throws {
        let storage = MemoryStorage()
        let group = OutboxGroup(id: "g", members: ["alice", "bob", "carol"], distributionId: UUID().uuidString)
        let build = { (text("hi all", at: self.now), OutboxRecipient.group(group)) }
        do {
            let h = Harness(storage: storage)
            h.addPeer("bob", [(1, "b1")])
            h.addPeer("carol", [(1, "c1")])
            h.relay.offline = ["c1"]
            await #expect(throws: URLError.self) {
                try await h.outbox.sendMessage(id: "m1", timestamp: now, build: build)
            }
            h.outbox.schedule("later", in: "chat", at: Date().addingTimeInterval(3600))
            #expect(h.relay.texts(to: "b1").count == 1)
        }

        // Relaunch: a new Outbox over the same kv table.
        let h = Harness(storage: storage)
        h.addPeer("bob", [(1, "b1")])
        h.addPeer("carol", [(1, "c1")])
        #expect(h.outbox.pendingMessageIds == ["m1"])
        #expect(h.outbox.scheduledMessages.map(\.body) == ["later"])

        h.messages.states["m1"] = OutgoingMessageState(timestamp: now, status: .failed)
        h.messages.resend = { id in try? await h.outbox.sendMessage(id: id, timestamp: self.now, build: build) }
        await h.outbox.resendPending()

        // Bob was reached before the restart and isn't sent it again.
        #expect(h.relay.texts(to: "b1").isEmpty)
        #expect(h.relay.texts(to: "c1").count == 1)
        #expect(h.outbox.pendingMessageIds.isEmpty)
    }

    @Test func legacySendStateMigrates() async throws {
        let storage = MemoryStorage()
        try storage.setJSON(["m1", "m2"], forKey: "send.pending")
        try storage.setJSON(["bob"], forKey: "groupsent:m2")
        let scheduled = ScheduledSend(id: "s1", conversationId: "chat", body: "later", scheduledAt: 1)
        try storage.setJSON(scheduled, forKey: "sched:s1")

        let h = Harness(storage: storage)

        #expect(h.outbox.pendingMessageIds == ["m1", "m2"])
        #expect(h.outbox.scheduledMessages == [scheduled])
        #expect(storage.values["send.pending"] == nil)
        #expect(storage.values["groupsent:m2"] == nil)
        #expect(storage.values["sched:s1"] == nil)
        #expect(storage.values["outbox.queue"] != nil)

        // m2's group progress came along: bob isn't sent it again.
        h.addPeer("bob", [(1, "b1")])
        h.addPeer("carol", [(1, "c1")])
        let group = OutboxGroup(id: "g", members: ["alice", "bob", "carol"], distributionId: UUID().uuidString)
        try await h.outbox.sendMessage(id: "m2", timestamp: now) { (text("hi all", at: now), .group(group)) }
        #expect(h.relay.texts(to: "b1").isEmpty)
        #expect(h.relay.texts(to: "c1").count == 1)

        // The scheduled message is due and goes out once.
        await h.outbox.flushDueScheduled()
        await h.outbox.flushDueScheduled()
        #expect(h.messages.scheduledSent == [scheduled])
        #expect(h.outbox.scheduledMessages.isEmpty)
    }

    @Test func failedQueueReadDoesNotWipeIt() async throws {
        let storage = MemoryStorage()
        do {
            let h = Harness(storage: storage)
            h.outbox.schedule("first", in: "chat", at: Date().addingTimeInterval(3600))
            h.messages.states["m1"] = OutgoingMessageState(timestamp: now, status: .sending)
            h.addPeer("bob", [(1, "b1")])
            h.relay.offline = ["b1"]
            await #expect(throws: URLError.self) {
                try await h.outbox.sendMessage(id: "m1", timestamp: now) { (text("hi", at: now), .peer("bob")) }
            }
        }
        let saved = storage.values["outbox.queue"]
        #expect(saved != nil)

        // Relaunch while the database is busy: the load and the next access fail.
        storage.failingReads = 2
        let h = Harness(storage: storage)
        h.outbox.schedule("second", in: "chat", at: Date().addingTimeInterval(7200))
        #expect(storage.values["outbox.queue"] == saved)

        // The next access loads it and replays the change made meanwhile.
        #expect(h.outbox.scheduledMessages.map(\.body) == ["first", "second"])
        #expect(h.outbox.pendingMessageIds == ["m1"])

        // And it's saved: another relaunch still has both.
        let again = Harness(storage: storage)
        #expect(again.outbox.scheduledMessages.map(\.body) == ["first", "second"])
        #expect(again.outbox.pendingMessageIds == ["m1"])
    }

    @Test func failedLegacyReadDoesNotDropLegacyState() throws {
        let storage = MemoryStorage()
        try storage.setJSON(["m1"], forKey: "send.pending")
        storage.failingKeys["send.pending"] = 1   // the queue key is absent; the legacy read fails

        let h = Harness(storage: storage)
        #expect(storage.values["outbox.queue"] == nil)
        #expect(storage.values["send.pending"] != nil)

        #expect(h.outbox.pendingMessageIds == ["m1"])
        #expect(storage.values["send.pending"] == nil)
        #expect(storage.values["outbox.queue"] != nil)
    }

    @Test func unreadableQueueIsSetAsideNotMigratedOver() throws {
        let storage = MemoryStorage()
        let garbage = Data("not json".utf8)
        storage.values["outbox.queue"] = garbage
        try storage.setJSON(["m1"], forKey: "send.pending")

        let h = Harness(storage: storage)

        #expect(h.outbox.pendingMessageIds.isEmpty)
        #expect(storage.values["send.pending"] != nil)
        let aside = storage.values.filter { $0.key.hasPrefix("outbox.queue.unreadable.") }
        #expect(aside.count == 1)
        #expect(aside.first?.value == garbage)
    }

    @Test func undoTakesBackAMessageInsideItsWindow() async {
        let h = Harness()
        async let proceeds = h.outbox.holdForUndo(messageId: "m1", conversationId: "chat", seconds: 0.3)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(h.outbox.undoableSend?.messageId == "m1")
        #expect(h.outbox.takeBack("m1")?.conversationId == "chat")
        #expect(await proceeds == false)
        #expect(h.outbox.takeBack("m1") == nil)
    }
}
