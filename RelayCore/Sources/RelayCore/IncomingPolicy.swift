//
//  IncomingPolicy.swift
//  RelayCore
//
//  What a processed envelope means to the user: whether it alerts, with what
//  title and text, which delivered notifications it makes stale, and which
//  call signal it carries. The app and the NSE both ask this one place, and
//  only display the answer: the NSE as the lock-screen notification, the app
//  as its state, the "You were mentioned" alert and call handling.
//
//  Pure: everything it needs about stored state comes in through
//  `IncomingContext`, so the rules are tested without a database.
//

import Foundation

/// The app-wide notification preview level (`relay.notificationPrivacy`).
public enum PreviewLevel: String, Sendable, CaseIterable {
    case full, nameOnly, none

    public static let defaultsKey = "relay.notificationPrivacy"
    /// Never set: the sender's name only.
    public static let defaultValue: PreviewLevel = .nameOnly

    public init(defaults: UserDefaults?) {
        self = defaults?.string(forKey: Self.defaultsKey).flatMap(Self.init(rawValue:)) ?? Self.defaultValue
    }

    public var showsSenderName: Bool { self != .none }
    public var showsContent: Bool { self == .full }
}

/// What the policy needs to know about a conversation.
public struct ConversationFacts: Sendable, Equatable {
    /// A stranger's chat not yet accepted.
    public var isRequest: Bool
    /// Previews off for this chat, or it needs Face ID to open.
    public var hidesPreviews: Bool
    /// Messages disappear on a timer.
    public var disappears: Bool
    /// The resolved name of the chat's peer (see `DisplayNames`).
    public var title: String?

    public init(isRequest: Bool = false, hidesPreviews: Bool = false, disappears: Bool = false, title: String? = nil) {
        self.isRequest = isRequest
        self.hidesPreviews = hidesPreviews
        self.disappears = disappears
        self.title = title
    }

    /// No text of this chat may leave Relay (lock screen, snapshot, banner).
    var keepsTextPrivate: Bool { hidesPreviews || disappears }
}

/// Stored state the rules read. Lookups are closures so the app can answer
/// from memory and the NSE from the database, each only when asked.
public struct IncomingContext {
    public var previewLevel: PreviewLevel
    /// Our username, for @mentions.
    public var ownUsername: String?
    public var isBlocked: (_ account: String) -> Bool
    public var isMuted: (_ conversationId: String) -> Bool
    public var isPanicHidden: (_ conversationId: String) -> Bool
    public var conversation: (_ conversationId: String) -> ConversationFacts?
    /// The name for an account, or nil when none is known.
    public var displayName: (_ account: String) -> String?
    /// Our accepted 1:1 chat with `account`, if any.
    public var acceptedDirectChat: (_ account: String) -> String?
    /// The secret of a call link we created.
    public var callLinkSecret: (_ callId: String) -> String?

    public init(
        previewLevel: PreviewLevel,
        ownUsername: String?,
        isBlocked: @escaping (String) -> Bool = { _ in false },
        isMuted: @escaping (String) -> Bool = { _ in false },
        isPanicHidden: @escaping (String) -> Bool = { _ in false },
        conversation: @escaping (String) -> ConversationFacts? = { _ in nil },
        displayName: @escaping (String) -> String? = { _ in nil },
        acceptedDirectChat: @escaping (String) -> String? = { _ in nil },
        callLinkSecret: @escaping (String) -> String? = { _ in nil }
    ) {
        self.previewLevel = previewLevel
        self.ownUsername = ownUsername
        self.isBlocked = isBlocked
        self.isMuted = isMuted
        self.isPanicHidden = isPanicHidden
        self.conversation = conversation
        self.displayName = displayName
        self.acceptedDirectChat = acceptedDirectChat
        self.callLinkSecret = callLinkSecret
    }
}

/// A notification to show.
public struct IncomingAlert: Sendable, Equatable {
    public var title: String
    public var body: String
    /// Empty when nothing may tie the alert to a chat.
    public var conversationId: String
    public var senderAccount: String
    public var messageId: String
    public var missedCall: Bool

    public init(title: String, body: String, conversationId: String = "", senderAccount: String = "",
                messageId: String = "", missedCall: Bool = false) {
        self.title = title
        self.body = body
        self.conversationId = conversationId
        self.senderAccount = senderAccount
        self.messageId = messageId
        self.missedCall = missedCall
    }

    /// Something arrived, but whose and what is unknown. Names nobody.
    public static let pending = IncomingAlert(title: "Relay", body: "New message")
}

/// Delivered notifications that now show stale text.
public struct NotificationRemoval: Sendable, Equatable {
    public var conversationId: String
    /// Only this message's notification; nil removes every one in the chat.
    /// Notifications that don't name their message go either way.
    public var messageId: String?

    /// Whether a delivered notification (its thread and `relayMessageId`) is stale.
    public func matches(threadIdentifier: String, messageId shown: String?) -> Bool {
        guard threadIdentifier == conversationId else { return false }
        guard let messageId, let shown else { return true }
        return shown == messageId
    }
}

/// A line for the Siri/widget recent-chats snapshot.
public struct RecentChatEntry: Sendable, Equatable {
    public var conversationId: String
    public var text: String
    public var sender: String?
}

public struct IncomingDecision {
    /// The lock-screen notification, or nil to suppress it.
    public var alert: IncomingAlert?
    /// Sent with "Send Without Sound" (set even when muted: the NSE keeps it
    /// for whatever it shows next from the same push).
    public var quiet = false
    public var removal: NotificationRemoval?
    /// A call signal: the app hands it to the call manager, the NSE saves it
    /// for the app to replay.
    public var callSignal: CallInfo?
    /// A muted chat where we were @mentioned: the app's own alert for it.
    public var mention: IncomingAlert?
    /// A shared-notepad update, without its prefix.
    public var notepadContent: String?
    /// For the recent-chats snapshot (the NSE writes it; the app has its own).
    public var recentChat: RecentChatEntry?
}

public enum IncomingPolicy {
    public static let notepadPrefix = PendingControlStore.notepadPrefix
    static let stickerMarker = "__sticker__"

    public static func decide(_ result: ProcessedEnvelope, context: IncomingContext) -> IncomingDecision {
        var decision = IncomingDecision()

        // An unsend or edit: drop the notification that shows the old text.
        if result.removesNotifications, let conversationId = result.conversationId {
            decision.removal = NotificationRemoval(conversationId: conversationId, messageId: result.removedMessageId)
        }

        // The processor drops blocked senders; this keeps it so if that changes.
        if let peer = result.peerAccount, !peer.isEmpty, context.isBlocked(peer),
           result.notification != nil || result.callInfo != nil {
            return decision
        }

        if let call = callSignal(in: result) {
            decision.callSignal = call
            decision.alert = callAlert(call, peerAccount: result.peerAccount ?? "", context: context)
            return decision
        }

        // Duplicates, receipts and other invisible messages: nothing to show.
        guard let note = result.notification else { return decision }

        if result.outcome == .stored, let conversationId = result.conversationId {
            decision.notepadContent = notepadContent(of: note.body)
            decision.mention = mentionAlert(note, conversationId: conversationId, context: context)
        }
        decision.quiet = note.silent && !context.isPanicHidden(note.conversationId)
        decision.alert = messageAlert(note, context: context, recentChat: &decision.recentChat)
        return decision
    }

    /// The call signal to hand on: every one, in the order it arrived. The
    /// NSE saves it in the decrypt's own transaction, before `decide`.
    public static func callSignal(in result: ProcessedEnvelope) -> CallInfo? {
        result.callInfo
    }

    // MARK: - Rules

    /// HANGUP before we answered is a missed call; a join request for a link we
    /// made asks to be let in. Every other signal rings through VoIP push and
    /// CallKit, so it shows nothing here.
    static func callAlert(_ call: CallInfo, peerAccount: String, context: IncomingContext) -> IncomingAlert? {
        let showName = context.previewLevel.showsSenderName
        switch call.type {
        case .linkJoinRequest:
            // Only with the link's secret, so nobody can spam this banner.
            guard let secret = context.callLinkSecret(call.callId), secret == call.sdp else { return nil }
            let name = showName ? (context.displayName(call.callerAccount) ?? "Someone") : "Someone"
            return IncomingAlert(title: "Call link", body: "\(name) wants to join your call")
        case .hangup:
            // Only from someone we've accepted a chat with: anyone can send a
            // HANGUP, and calls from requests don't ring in the first place.
            guard let chatId = context.acceptedDirectChat(peerAccount), !context.isPanicHidden(chatId)
            else { return nil }
            let name = showName ? (context.displayName(peerAccount) ?? "Relay") : "Relay"
            // With previews off entirely, nothing ties the banner to a chat.
            return IncomingAlert(title: name, body: "Missed call",
                                 conversationId: showName ? chatId : "", missedCall: true)
        default:
            return nil
        }
    }

    static func messageAlert(_ note: NotificationContent, context: IncomingContext,
                             recentChat: inout RecentChatEntry?) -> IncomingAlert? {
        let conversationId = note.conversationId
        if context.isPanicHidden(conversationId) { return nil }
        // An @mention of us still shows in a muted chat.
        if context.isMuted(conversationId), !mentionsUs(note.body, context: context) { return nil }

        let facts = context.conversation(conversationId)
        let title = facts?.title ?? "Relay"
        let level = context.previewLevel

        // A stranger's first messages never show their text.
        if facts?.isRequest == true {
            return IncomingAlert(title: level == .none ? "Relay" : title, body: "Sent you a message request",
                                 conversationId: conversationId, senderAccount: note.senderAccount,
                                 messageId: note.messageId)
        }

        // Disappearing and preview-hidden chats stay out of the snapshot.
        if facts?.keepsTextPrivate != true {
            recentChat = RecentChatEntry(
                conversationId: conversationId,
                text: note.body.hasPrefix(notepadPrefix)
                    ? lockScreenBody(note.body)
                    : RecentChatsSnapshot.previewText(body: note.body, attachmentType: nil),
                sender: context.displayName(note.senderAccount)
            )
        }

        // The app level wins; a chat's own hidden previews mean name only.
        switch level {
        case .none:
            return IncomingAlert(title: "New Message", body: "You have a new message")
        case .nameOnly:
            return IncomingAlert(title: title, body: "New Message", conversationId: conversationId,
                                 senderAccount: note.senderAccount, messageId: note.messageId)
        case .full where facts?.hidesPreviews == true:
            return IncomingAlert(title: title, body: "New Message", conversationId: conversationId,
                                 senderAccount: note.senderAccount, messageId: note.messageId)
        case .full:
            return IncomingAlert(title: title, body: lockScreenBody(note.body), conversationId: conversationId,
                                 senderAccount: note.senderAccount, messageId: note.messageId)
        }
    }

    /// The app's own alert for an @mention in a muted chat. Nothing for a
    /// hidden chat or a request; no text where previews are off, a Face ID
    /// lock is set or messages disappear.
    static func mentionAlert(_ note: NotificationContent, conversationId: String,
                             context: IncomingContext) -> IncomingAlert? {
        guard mentionsUs(note.body, context: context),
              context.isMuted(conversationId),
              !context.isPanicHidden(conversationId),
              let facts = context.conversation(conversationId), !facts.isRequest
        else { return nil }
        let level = context.previewLevel
        let body = level.showsContent && !facts.keepsTextPrivate ? Spoilers.redact(note.body)
            : level.showsSenderName ? "by \(context.displayName(note.senderAccount) ?? "")"
            : ""
        return IncomingAlert(title: "You were mentioned", body: body, conversationId: conversationId,
                             senderAccount: note.senderAccount)
    }

    static func mentionsUs(_ body: String, context: IncomingContext) -> Bool {
        context.ownUsername.map { Mentions.contains(body, username: $0) } ?? false
    }

    /// Lock-screen text for a message body: markers get words, spoilers stay hidden.
    public static func lockScreenBody(_ body: String) -> String {
        if body.hasPrefix(notepadPrefix) { return "📝 Updated the shared notepad" }
        if body == stickerMarker { return "Sent a sticker" }
        return Spoilers.redact(body)
    }

    /// The notepad's new content, if `body` is a notepad update.
    public static func notepadContent(of body: String) -> String? {
        body.hasPrefix(notepadPrefix) ? String(body.dropFirst(notepadPrefix.count)) : nil
    }
}
