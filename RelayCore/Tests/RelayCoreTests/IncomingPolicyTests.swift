//
//  IncomingPolicyTests.swift
//  RelayCoreTests
//
//  The rules for what a new message means: alert or not, with what text,
//  which notifications go stale, which call signals are kept.
//

import Foundation
import LibSignalClient
import SecureStorage
import Testing

@testable import RelayCore

// MARK: - Fixtures

private func message(
    _ body: String, in conversationId: String = "c1", from sender: String = "alice",
    outcome: ProcessedEnvelope.Outcome = .stored, silent: Bool = false
) -> ProcessedEnvelope {
    ProcessedEnvelope(
        outcome: outcome, peerAccount: sender, conversationId: conversationId,
        notification: NotificationContent(senderAccount: sender, conversationId: conversationId, body: body,
                                          messageId: "m1", silent: silent)
    )
}

private func call(_ type: CallInfo.CallType, from caller: String = "alice", sdp: String = "") -> ProcessedEnvelope {
    ProcessedEnvelope(outcome: .applied, peerAccount: caller,
                      callInfo: CallInfo(callId: "call1", type: type, sdp: sdp, ice: "", callerAccount: caller))
}

private func context(
    level: PreviewLevel = .full,
    me: String? = "me",
    muted: Set<String> = [],
    blocked: Set<String> = [],
    hidden: Set<String> = [],
    chats: [String: ConversationFacts] = ["c1": ConversationFacts(title: "Alice")],
    names: [String: String] = ["alice": "Alice"],
    accepted: [String: String] = [:],
    secrets: [String: String] = [:]
) -> IncomingContext {
    IncomingContext(
        previewLevel: level,
        ownUsername: me,
        isBlocked: { blocked.contains($0) },
        isMuted: { muted.contains($0) },
        isPanicHidden: { hidden.contains($0) },
        conversation: { chats[$0] },
        displayName: { names[$0] },
        acceptedDirectChat: { accepted[$0] },
        callLinkSecret: { secrets[$0] }
    )
}

// MARK: - Mute and @mentions

struct MuteTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let muted: Bool
        let body: String
        let alerts: Bool
        let mentionAlert: Bool
        var testDescription: String { name }
    }

    @Test(arguments: [
        Case(name: "muted chat is suppressed", muted: true, body: "hi", alerts: false, mentionAlert: false),
        Case(name: "@mention overrides mute", muted: true, body: "hi @me", alerts: true, mentionAlert: true),
        Case(name: "@mention is case-insensitive", muted: true, body: "@ME look", alerts: true, mentionAlert: true),
        Case(name: "longer name is not a mention", muted: true, body: "hi @meow", alerts: false, mentionAlert: false),
        Case(name: "unmuted chat alerts", muted: false, body: "hi", alerts: true, mentionAlert: false),
        Case(name: "unmuted @mention needs no extra alert", muted: false, body: "hi @me", alerts: true, mentionAlert: false),
    ])
    func mute(_ c: Case) {
        let decision = IncomingPolicy.decide(message(c.body), context: context(muted: c.muted ? ["c1"] : []))
        #expect((decision.alert != nil) == c.alerts)
        #expect((decision.mention != nil) == c.mentionAlert)
    }

    @Test func mentionAlertFollowsPreviewLevel() {
        let muted: Set<String> = ["c1"]
        let full = IncomingPolicy.decide(message("hi @me ||secret||"), context: context(muted: muted))
        #expect(full.mention == IncomingAlert(title: "You were mentioned", body: Spoilers.redact("hi @me ||secret||"),
                                              conversationId: "c1", senderAccount: "alice"))
        let nameOnly = IncomingPolicy.decide(message("hi @me"), context: context(level: .nameOnly, muted: muted))
        #expect(nameOnly.mention?.body == "by Alice")
        let none = IncomingPolicy.decide(message("hi @me"), context: context(level: .none, muted: muted))
        #expect(none.mention?.body == "")
        let disappearing = IncomingPolicy.decide(message("hi @me"), context: context(
            muted: muted, chats: ["c1": ConversationFacts(disappears: true, title: "Alice")]))
        #expect(disappearing.mention?.body == "by Alice")
    }

    @Test func noMentionAlertWithoutUsername() {
        let decision = IncomingPolicy.decide(message("hi @me"), context: context(me: nil, muted: ["c1"]))
        #expect(decision.alert == nil)
        #expect(decision.mention == nil)
    }
}

// MARK: - Message requests and previews

struct PreviewTests {
    @Test(arguments: [
        (PreviewLevel.full, "Alice"),
        (.nameOnly, "Alice"),
        (.none, "Relay"),
    ])
    func requestHidesText(level: PreviewLevel, title: String) {
        let ctx = context(level: level, muted: ["c1"],
                          chats: ["c1": ConversationFacts(isRequest: true, title: "Alice")])
        let decision = IncomingPolicy.decide(message("buy crypto @me"), context: ctx)
        #expect(decision.alert?.title == title)
        #expect(decision.alert?.body == "Sent you a message request")
        #expect(decision.recentChat == nil)
        // No "You were mentioned" from a stranger either.
        #expect(decision.mention == nil)
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let level: PreviewLevel
        let facts: ConversationFacts?
        let body: String
        let title: String
        let shown: String
        let tiedToChat: Bool
        var testDescription: String { name }
    }

    @Test(arguments: [
        Case(name: "full", level: .full, facts: ConversationFacts(title: "Alice"), body: "hello",
             title: "Alice", shown: "hello", tiedToChat: true),
        Case(name: "full, spoiler", level: .full, facts: ConversationFacts(title: "Alice"), body: "||boo||",
             title: "Alice", shown: Spoilers.redact("||boo||"), tiedToChat: true),
        Case(name: "full, chat hides previews", level: .full,
             facts: ConversationFacts(hidesPreviews: true, title: "Alice"), body: "hello",
             title: "Alice", shown: "New Message", tiedToChat: true),
        Case(name: "name only", level: .nameOnly, facts: ConversationFacts(title: "Alice"), body: "hello",
             title: "Alice", shown: "New Message", tiedToChat: true),
        Case(name: "none", level: .none, facts: ConversationFacts(title: "Alice"), body: "hello",
             title: "New Message", shown: "You have a new message", tiedToChat: false),
        Case(name: "unknown chat", level: .full, facts: nil, body: "hello",
             title: "Relay", shown: "hello", tiedToChat: true),
        Case(name: "notepad", level: .full, facts: ConversationFacts(title: "Alice"),
             body: "__relay_notepad__groceries", title: "Alice", shown: "📝 Updated the shared notepad", tiedToChat: true),
        Case(name: "sticker", level: .full, facts: ConversationFacts(title: "Alice"), body: "__sticker__",
             title: "Alice", shown: "Sent a sticker", tiedToChat: true),
    ])
    func previewLevels(_ c: Case) {
        let chats = c.facts.map { ["c1": $0] } ?? [:]
        let decision = IncomingPolicy.decide(message(c.body), context: context(level: c.level, chats: chats))
        #expect(decision.alert?.title == c.title)
        #expect(decision.alert?.body == c.shown)
        #expect((decision.alert?.conversationId == "c1") == c.tiedToChat)
    }

    @Test func panicHiddenChatShowsNothing() {
        let decision = IncomingPolicy.decide(message("hi @me", silent: true),
                                             context: context(muted: ["c1"], hidden: ["c1"]))
        #expect(decision.alert == nil)
        #expect(decision.mention == nil)
        #expect(decision.quiet == false)
    }

    @Test func silentMessageIsQuiet() {
        #expect(IncomingPolicy.decide(message("hi", silent: true), context: context()).quiet)
        #expect(!IncomingPolicy.decide(message("hi"), context: context()).quiet)
    }

    @Test(arguments: [
        (ConversationFacts(title: "Alice"), true),
        (ConversationFacts(hidesPreviews: true, title: "Alice"), false),
        (ConversationFacts(disappears: true, title: "Alice"), false),
    ])
    func recentChatsSnapshot(facts: ConversationFacts, kept: Bool) {
        let decision = IncomingPolicy.decide(message("hello"), context: context(chats: ["c1": facts]))
        #expect((decision.recentChat != nil) == kept)
        if kept { #expect(decision.recentChat == RecentChatEntry(conversationId: "c1", text: "hello", sender: "Alice")) }
    }

    @Test func notepadContentOnlyWhenStored() {
        let stored = IncomingPolicy.decide(message("__relay_notepad__eggs"), context: context())
        #expect(stored.notepadContent == "eggs")
        let duplicate = IncomingPolicy.decide(message("__relay_notepad__eggs", outcome: .duplicate), context: context())
        #expect(duplicate.notepadContent == nil)
    }
}

// MARK: - Blocked senders

struct BlockedTests {
    @Test func processorDropIsSilent() {
        let dropped = ProcessedEnvelope(outcome: .ignored, peerAccount: "mallory")
        let decision = IncomingPolicy.decide(dropped, context: context(blocked: ["mallory"]))
        #expect(decision.alert == nil)
        #expect(decision.callSignal == nil)
        #expect(decision.mention == nil)
    }

    @Test(arguments: [
        message("hi @me", from: "mallory"),
        call(.offer, from: "mallory"),
        call(.hangup, from: "mallory"),
    ])
    func blockedSenderIsDropped(_ result: ProcessedEnvelope) {
        let ctx = context(muted: ["c1"], blocked: ["mallory"], accepted: ["mallory": "c1"])
        let decision = IncomingPolicy.decide(result, context: ctx)
        #expect(decision.alert == nil)
        #expect(decision.callSignal == nil)
        #expect(decision.mention == nil)
        #expect(decision.recentChat == nil)
    }
}

// MARK: - Calls

struct CallTests {
    @Test(arguments: [CallInfo.CallType.offer, .answer, .ice, .busy, .ringing, .groupRing, .groupJoin, .groupLeave])
    func signalIsKeptNotShown(_ type: CallInfo.CallType) {
        let decision = IncomingPolicy.decide(call(type), context: context(accepted: ["alice": "c1"]))
        #expect(decision.callSignal?.type == type)
        #expect(decision.callSignal?.callId == "call1")
        #expect(decision.alert == nil)
    }

    @Test func hangupFromAcceptedChatIsMissedCall() {
        let decision = IncomingPolicy.decide(call(.hangup), context: context(accepted: ["alice": "c1"]))
        #expect(decision.callSignal?.type == .hangup)
        #expect(decision.alert == IncomingAlert(title: "Alice", body: "Missed call", conversationId: "c1", missedCall: true))
    }

    @Test func hangupWithPreviewsOffNamesNobody() {
        let decision = IncomingPolicy.decide(call(.hangup), context: context(level: .none, accepted: ["alice": "c1"]))
        #expect(decision.alert == IncomingAlert(title: "Relay", body: "Missed call", missedCall: true))
    }

    @Test(arguments: [
        ([String: String](), [String](), "no chat"),
        (["alice": "c1"], ["c1"], "hidden chat"),
    ])
    func hangupWithoutVisibleChatShowsNothing(accepted: [String: String], hidden: [String], _: String) {
        let decision = IncomingPolicy.decide(call(.hangup), context: context(hidden: Set(hidden), accepted: accepted))
        #expect(decision.alert == nil)
        #expect(decision.callSignal != nil)
    }

    @Test(arguments: [
        ("s3cret", "s3cret", true),
        ("s3cret", "guess", false),
        (nil, "guess", false),
    ] as [(String?, String, Bool)])
    func linkJoinRequestNeedsSecret(stored: String?, sent: String, shows: Bool) {
        let secrets = stored.map { ["call1": $0] } ?? [:]
        let decision = IncomingPolicy.decide(call(.linkJoinRequest, sdp: sent), context: context(secrets: secrets))
        #expect((decision.alert == IncomingAlert(title: "Call link", body: "Alice wants to join your call")) == shows)
        #expect(shows || decision.alert == nil)
    }

    @Test func callOfferIsPersistedForTheApp() throws {
        let store = try makeStore()
        let now = Date()
        let offer = CallInfo(callId: "call1", type: .offer, sdp: "v=0", ice: "", callerAccount: "alice")
        PendingCallStore.save(offer, in: store, now: now.addingTimeInterval(-1))
        PendingCallStore.save(CallInfo(callId: "call1", type: .ice, sdp: "", ice: "cand", callerAccount: "alice"),
                              in: store, now: now)
        PendingCallStore.save(CallInfo(callId: "old", type: .offer, sdp: "", ice: "", callerAccount: "alice"),
                              in: store, now: now.addingTimeInterval(-600))

        let saved = PendingCallStore.messages(in: store, now: now)
        #expect(saved.count == 3)
        // Arrival order; the stale one is reported for deletion, not replay.
        #expect(saved.map { $0.call?.callId } == [nil, "call1", "call1"])
        #expect(saved[1].call?.type == .offer)
        #expect(saved[1].call?.sdp == "v=0")
        #expect(saved[2].call?.ice == "cand")

        for row in saved { PendingCallStore.remove(row.key, from: store) }
        #expect(PendingCallStore.messages(in: store, now: now).isEmpty)
    }

    @Test func legacyOfferStillReplays() throws {
        let store = try makeStore()
        let legacy = PendingCallOffer(callId: "g1", callerAccount: "alice", sdp: "v=0", isGroupRing: true,
                                      groupId: "grp", ice: "cand", participants: ["alice", "me"])
        try store.database.run("INSERT INTO kv (key, value) VALUES (?, ?)",
                               [.text(PendingCallStore.offerPrefix + "g1"), .blob(try JSONEncoder().encode(legacy))])
        let offers = PendingCallStore.offers(in: store)
        #expect(offers.count == 1)
        #expect(offers.first?.call.type == .groupRing)
        #expect(offers.first?.call.participants == ["alice", "me"])
    }
}

// MARK: - Removing stale notifications

struct RemovalTests {
    private func edit(removing messageId: String?) -> ProcessedEnvelope {
        var result = ProcessedEnvelope(outcome: .applied, peerAccount: "alice", conversationId: "c1")
        result.removesNotifications = true
        result.removedMessageId = messageId
        return result
    }

    @Test(arguments: ["m1", nil] as [String?])
    func editOrDeleteRemovesNotification(_ messageId: String?) {
        let decision = IncomingPolicy.decide(edit(removing: messageId), context: context())
        #expect(decision.removal == NotificationRemoval(conversationId: "c1", messageId: messageId))
        #expect(decision.alert == nil)
    }

    @Test func plainMessageRemovesNothing() {
        #expect(IncomingPolicy.decide(message("hi"), context: context()).removal == nil)
    }

    @Test(arguments: [
        // removal's message, delivered thread, delivered message id, stale?
        ("m1", "c1", "m1", true),
        ("m1", "c1", "m2", false),
        ("m1", "c1", nil, true),
        ("m1", "c2", "m1", false),
        (nil, "c1", "m2", true),
        (nil, "c2", nil, false),
    ] as [(String?, String, String?, Bool)])
    func matches(removed: String?, thread: String, shown: String?, stale: Bool) {
        let removal = NotificationRemoval(conversationId: "c1", messageId: removed)
        #expect(removal.matches(threadIdentifier: thread, messageId: shown) == stale)
    }
}

// MARK: - Display names

struct DisplayNameTests {
    @Test(arguments: [
        ("Ally", "Alice Smith", "alice", "Ally"),
        (nil, "Alice Smith", "alice", "Alice Smith"),
        ("", "Alice Smith", "alice", "Alice Smith"),
        (nil, nil, "alice", "alice"),
        (nil, "", "alice", "alice"),
        (nil, nil, nil, nil),
    ] as [(String?, String?, String?, String?)])
    func order(nickname: String?, profile: String?, username: String?, expected: String?) {
        #expect(DisplayNames.pick(nickname: nickname, profileName: profile, username: username) == expected)
    }

    @Test func resolvesFromStore() throws {
        let store = try makeStore()
        #expect(DisplayNames.resolve(account: "acct", username: "alice", in: store) == "alice")
        try store.database.run("INSERT INTO profiles (account_id, display_name) VALUES ('acct', 'Alice Smith')")
        #expect(DisplayNames.resolve(account: "acct", username: "alice", in: store) == "Alice Smith")
        let link = Data(#"{"contactId":"contact","name":"Alice in Contacts","phones":[]}"#.utf8)
        try store.database.run("INSERT INTO kv (key, value) VALUES ('contact-link:acct', ?)", [.blob(link)])
        #expect(DisplayNames.resolve(account: "acct", username: "alice", in: store) == "Alice in Contacts")
        // The app stores nicknames as UTF-8 blobs.
        try store.database.run("INSERT INTO kv (key, value) VALUES ('nick:acct', ?)", [.blob(Data("Ally".utf8))])
        #expect(DisplayNames.resolve(account: "acct", username: "alice", in: store) == "Ally")
        #expect(DisplayNames.resolve(account: "", username: "alice", in: store) == "alice")
    }

    @Test func storedContextReadsConversation() throws {
        let store = try makeStore()
        try store.database.run("""
            INSERT INTO conversations (id, peer_account, peer_username, created_at, accepted, hide_previews,
                                       require_biometric_chat, disappearing_seconds)
            VALUES ('c1', 'acct', 'alice', 0, 0, 0, 1, 30)
            """)
        let facts = IncomingContext.conversationFacts("c1", in: store)
        #expect(facts == ConversationFacts(isRequest: true, hidesPreviews: true, disappears: true, title: "alice"))
        #expect(IncomingContext.conversationFacts("missing", in: store) == nil)
    }

    /// Lock-screen titles use the nickname, as the app does. (The extension
    /// used to read the nickname blob as text, so it never matched.)
    @Test func lockScreenTitleUsesNickname() throws {
        let store = try makeStore()
        try store.database.run(
            "INSERT INTO conversations (id, peer_account, peer_username, created_at) VALUES ('c1', 'acct', 'alice', 0)")
        try store.database.run("INSERT INTO profiles (account_id, display_name) VALUES ('acct', 'Alice Smith')")
        let link = Data(#"{"contactId":"contact","name":"Alice in Contacts","phones":[]}"#.utf8)
        try store.database.run("INSERT INTO kv (key, value) VALUES ('contact-link:acct', ?)", [.blob(link)])
        let linkedContext = context(chats: ["c1": try #require(IncomingContext.conversationFacts("c1", in: store))])
        #expect(IncomingPolicy.decide(message("hi", from: "acct"), context: linkedContext).alert?.title == "Alice in Contacts")
        try store.database.run("INSERT INTO kv (key, value) VALUES ('nick:acct', ?)", [.blob(Data("Ally".utf8))])
        let ctx = context(chats: ["c1": try #require(IncomingContext.conversationFacts("c1", in: store))])
        let decision = IncomingPolicy.decide(message("hi", from: "acct"), context: ctx)
        #expect(decision.alert?.title == "Ally")
    }
}

// MARK: - Store

private final class TestCredentials: IdentityCredentialProviding {
    let identity = IdentityKeyPair.generate()
    func identityKeyPair() throws -> IdentityKeyPair { identity }
    func registrationId() throws -> UInt32 { 1 }
}

private func makeStore() throws -> SecureStore {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("relaycore-test-\(UUID().uuidString).db").path
    return try SecureStore(path: path, key: .random(), credentials: TestCredentials())
}
