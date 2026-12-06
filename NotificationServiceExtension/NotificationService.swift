//
//  NotificationService.swift
//  NotificationServiceExtension
//
//  Decrypts the pushed envelope with the same EnvelopeProcessor the app uses,
//  against the App Group SQLCipher store, and fills in the banner with the
//  sender and preview. APNs only ever carries ciphertext or nothing.
//

import CryptoCore
import Intents
import RelayCore
import RelayKit
import SecureStorage
import UserNotifications

class NotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?
    /// The message shown was sent with "Send Without Sound".
    private var deliverQuietly = false

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent)
        bestAttemptContent = content

        guard let content else {
            contentHandler(request.content)
            return
        }

        // Two modes:
        //  - Contentless wake: no "e" in the payload. Fetch the queued
        //    envelopes from the relay and decrypt them.
        //  - Ciphertext in push (the app's default): "e" carries the encrypted envelope.
        //    Decrypt it directly.
        Task { [weak self] in
            let outcome: DecryptOutcome?
            if let self, let embedded = self.decryptEmbedded(request) {
                outcome = embedded
            } else {
                outcome = await self?.fetchAndDecrypt()
            }
            self?.present(outcome, into: content, contentHandler: contentHandler)
        }
    }

    private func present(
        _ outcome: DecryptOutcome?,
        into content: UNMutableNotificationContent,
        contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        switch outcome {
        case .show(let alert) where !alert.conversationId.isEmpty
            && PanicHiddenChats.load().contains(alert.conversationId):
            // Hidden by Panic Mode: nothing on the lock screen, no Siri donation.
            contentHandler(UNMutableNotificationContent())
        case .show(let alert):
            let title = alert.title, conversationId = alert.conversationId
            let senderAccount = alert.senderAccount, messageId = alert.messageId
            // Sender, preview, and the conversation id for tap-to-navigate.
            content.title = title
            content.body = alert.body
            content.categoryIdentifier = alert.missedCall ? "RELAY_MISSED_CALL" : "RELAY_MESSAGE"
            // Stacked notifications read "3 more messages from <name>", only
            // when the name may be shown at all.
            if !conversationId.isEmpty, title != "Relay", title != "New Message" {
                content.summaryArgument = title
            }
            if !conversationId.isEmpty {
                var info = content.userInfo
                info["conversationId"] = conversationId
                // Lets an unsend, edit or expiry remove just this banner.
                if !messageId.isEmpty { info[Self.messageIdKey] = messageId }
                content.userInfo = info
                content.threadIdentifier = conversationId
            }
            // A Focus filter that leaves this chat out, or a message sent
            // without sound: delivered quietly.
            let quiet = deliverQuietly || (FocusChatFilter.load().map {
                $0.silencesOtherChats && !conversationId.isEmpty && !$0.allows(conversationId)
            } ?? false)
            if quiet {
                content.interruptionLevel = .passive
                if deliverQuietly { content.sound = nil }
            }
            // Wrap in INSendMessageIntent so iOS shows the sender's avatar, but only
            // when the preview level allows the name. In "none" mode nothing about
            // the sender goes to the system.
            guard PreviewLevel(defaults: UserDefaults(suiteName: RelayStore.appGroupId)).showsSenderName,
                  !senderAccount.isEmpty, !conversationId.isEmpty
            else {
                contentHandler(content)
                return
            }
            let communication = enriched(content: content, senderName: title, conversationId: conversationId)
            if quiet, let copy = communication.mutableCopy() as? UNMutableNotificationContent {
                copy.interruptionLevel = .passive
                if deliverQuietly { copy.sound = nil }
                contentHandler(copy)
            } else {
                contentHandler(communication)
            }
        case .suppress, .none:
            // Call signalling (handled by VoIP push), a duplicate the app already
            // drained, a control message, or nothing to fetch. Suppress instead of
            // showing a generic "New message" banner.
            contentHandler(UNMutableNotificationContent())
        }
    }

    override func serviceExtensionTimeWillExpire() {
        guard let contentHandler, let bestAttemptContent else { return }
        // Out of time before decrypting, so the sender is unknown: while Panic
        // Mode hides chats, even the server's generic "New message" could be
        // from one of them (as with pendingMessageOutcome).
        contentHandler(PanicHiddenChats.load().isEmpty ? bestAttemptContent : UNMutableNotificationContent())
    }

    // MARK: - Communication Notification enrichment

    /// Builds a communication notification. The donated intent carries no
    /// message content, since iOS keeps donations outside Relay's encryption,
    /// and identifies the sender only by the local conversation id, never the
    /// account id.
    private func enriched(
        content: UNMutableNotificationContent,
        senderName: String,
        conversationId: String
    ) -> UNNotificationContent {
        var nameComponents = PersonNameComponents()
        let parts = senderName.split(separator: " ", maxSplits: 1)
        nameComponents.givenName  = parts.first.map(String.init) ?? senderName
        if parts.count > 1 { nameComponents.familyName = String(parts[1]) }

        var image: INImage? = nil
        if let data = avatarData(forConversationId: conversationId) {
            image = INImage(imageData: data)
        }

        let sender = INPerson(
            personHandle: INPersonHandle(value: conversationId, type: .unknown),
            nameComponents: nameComponents,
            displayName: senderName,
            image: image,
            contactIdentifier: nil,
            customIdentifier: conversationId,
            isMe: false,
            suggestionType: .none
        )

        let intent = INSendMessageIntent(
            recipients: nil,
            outgoingMessageType: .outgoingMessageText,
            content: nil,
            speakableGroupName: nil,
            conversationIdentifier: conversationId,
            serviceName: nil,
            sender: sender,
            attachments: nil
        )

        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate(completion: nil)

        return (try? content.updating(from: intent)) ?? content
    }

    private func avatarData(forConversationId id: String) -> Data? {
        guard !id.isEmpty,
              let dir = FileManager.default.containerURL(
                  forSecurityApplicationGroupIdentifier: RelayStore.appGroupId
              )?.appendingPathComponent("relay-avatars", isDirectory: true)
        else { return nil }
        return (try? Data(contentsOf: dir.appendingPathComponent(id))).flatMap(ShareSeal.open)
    }

    // MARK: - Decryption

    /// userInfo key naming the message a banner announces (shared with the app).
    static let messageIdKey = "relayMessageId"

    private enum DecryptOutcome {
        case show(IncomingAlert)
        case suppress // decrypted, but nothing to show
    }

    // Ciphertext-in-push path: the envelope is in the payload as "e". Returns
    // nil when it isn't, so the caller fetches from the queue instead.
    private func decryptEmbedded(_ request: UNNotificationRequest) -> DecryptOutcome? {
        guard
            let encoded = request.content.userInfo["e"] as? String,
            let data = Data(base64Encoded: encoded),
            let envelope = IncomingEnvelope(serializedEnvelope: data)
        else { return nil }

        let appGroupId = RelayStore.appGroupId
        guard
            let storage = try? RelayStore.open(appGroupId: appGroupId),
            let account = try? RelayStore.loadAccount(appGroupId: appGroupId),
            let engine = try? storage.makeCryptoEngine(accountId: account.accountId, deviceId: account.deviceId)
        else { return nil }

        // Blocked senders are still decrypted to keep the ratchet in sync; the
        // processor drops them before storing, as in the app.
        let blocked = RelayStore.blockedAccounts(in: storage)
        // The ratchet advances and the app can't decrypt this again, so the
        // control payloads for the app are saved in the same transaction.
        // When the app holds the lock, wait once more (see fetchAndDecrypt).
        var result: ProcessedEnvelope?
        for wait in [Self.lockTimeout, Self.appLockWait] {
            let processor = EnvelopeProcessor(
                storage: storage,
                engine: engine,
                ownAccountId: account.accountId,
                sealedSenderTrustRoot: RelaySealedSender.trustRoot,
                processLock: .envelopeProcessing(appGroupId: appGroupId, timeout: wait)
            )
            do {
                result = try processor.process(envelope, blockedAccounts: blocked, persist: {
                    self.persistForApp($0, envelopeId: envelope.id, in: storage)
                })
                break
            } catch is CrossProcessLock.Timeout {
                continue
            } catch {
                return .suppress
            }
        }
        // Still held: the app will process the (still queued) envelope.
        guard let result else { return Self.pendingMessageOutcome }
        return outcome(for: result, storage: storage, account: account)
    }

    // Contentless push: the payload carries no message data at all, only a
    // wake. Fetch this device's queued envelopes, decrypt and store them, and
    // ack each one so the server dequeues it.
    /// What the app needs from an envelope the extension decrypted, saved in
    /// the same transaction as the decrypt (the app can't decrypt it again):
    /// control payloads, and every call signal for the app to replay.
    private func persistForApp(_ result: ProcessedEnvelope, envelopeId: String, in storage: SecureStore) {
        PendingControlStore.persist(result, envelopeId: envelopeId, in: storage)
        if let callInfo = IncomingPolicy.callSignal(in: result) {
            PendingCallStore.save(callInfo, in: storage)
        }
    }

    /// How long to wait for the app's envelope lock before leaving the work to it.
    private static let lockTimeout: TimeInterval = 8
    /// A second, longer wait when the app holds the lock. With the first
    /// wait and the fetch, this stays inside the extension's ~30 s.
    private static let appLockWait: TimeInterval = 14

    /// Shown when the app holds the lock: something arrived, but it's the app's
    /// to decrypt. Names nobody. Not shown while Panic Mode hides chats: it
    /// could be from one of them.
    private static var pendingMessageOutcome: DecryptOutcome {
        PanicHiddenChats.load().isEmpty
            ? .show(.pending)
            : .suppress
    }

    private func fetchAndDecrypt() async -> DecryptOutcome? {
        let appGroupId = RelayStore.appGroupId
        guard
            let storage = try? RelayStore.open(appGroupId: appGroupId),
            let account = try? RelayStore.loadAccount(appGroupId: appGroupId),
            let engine = try? storage.makeCryptoEngine(accountId: account.accountId, deviceId: account.deviceId)
        else { return nil }

        // Sign with the device auth key, shared via the App Group keychain. The
        // relay refuses HTTP Basic once a key is set.
        let keychain = KeychainSecureStore(configuration: KeychainConfiguration(accessGroup: appGroupId))
        let api = RelayAPIClient(
            baseURL: account.serverURL,
            credentials: RelayCredentials(
                accountId: account.accountId,
                deviceId: account.deviceId,
                password: account.password
            ),
            signer: RelayClosureSigner(
                // Only the app creates the auth key.
                sign: { try? keychain.signDeviceAuthorizationPayload($0, createIfMissing: false) },
                publicKey: { try? keychain.deviceAuthorizationPublicKey(createIfMissing: false) }
            )
        )
        guard let envelopes = try? await api.fetchQueue(), !envelopes.isEmpty else { return nil }

        // The trust root lets sealed-sender envelopes (empty sender) decrypt here;
        // ownAccountId resolves self-sync copies.
        func makeProcessor(lockTimeout: TimeInterval) -> EnvelopeProcessor {
            EnvelopeProcessor(
                storage: storage,
                engine: engine,
                ownAccountId: account.accountId,
                sealedSenderTrustRoot: RelaySealedSender.trustRoot,
                processLock: .envelopeProcessing(appGroupId: appGroupId, timeout: lockTimeout)
            )
        }
        var processor = makeProcessor(lockTimeout: Self.lockTimeout)
        var waitedForApp = false

        // Blocked senders are still decrypted to keep the ratchet in sync; the
        // processor drops them before storing, as in the app.
        let blocked = RelayStore.blockedAccounts(in: storage)

        var latest: DecryptOutcome?
        envelopes: for envelope in envelopes {
            // The ratchet advances and the app can't decrypt this again, so the
            // control payloads for the app are saved in the same transaction.
            var result: ProcessedEnvelope?
            while true {
                do {
                    result = try processor.process(envelope, blockedAccounts: blocked, persist: {
                        self.persistForApp($0, envelopeId: envelope.id, in: storage)
                    })
                } catch is CrossProcessLock.Timeout {
                    // The app is processing, usually because it was just
                    // opened. Wait once more: it will have stored this
                    // envelope, so it comes back as a duplicate and nothing
                    // generic is shown over the app's own banner.
                    if !waitedForApp {
                        waitedForApp = true
                        processor = makeProcessor(lockTimeout: Self.appLockWait)
                        continue
                    }
                    // Still held (the app is suspended holding it): leave this
                    // and the rest queued, unacked, for the app.
                    if latest == nil { latest = Self.pendingMessageOutcome }
                    break envelopes
                } catch where EnvelopeProcessor.isTransientStorageFailure(error) {
                    // Rolled back with nothing lost: leave this and the rest
                    // queued, unacked, for the app.
                    if latest == nil { latest = Self.pendingMessageOutcome }
                    break envelopes
                } catch {
                    result = nil
                }
                break
            }
            // Ack stored and poison messages alike, as the app does. Ephemeral
            // envelopes never queue.
            try? await api.ackMessage(envelopeId: envelope.id)
            guard let result else { continue }
            let mapped = outcome(for: result, storage: storage, account: account)
            // Prefer a visible message over a suppress when the queue has several.
            if case .show = mapped { latest = mapped }
            else if latest == nil { latest = mapped }
        }
        return latest
    }

    /// Shows what the Incoming policy decided for one envelope.
    private func outcome(for result: ProcessedEnvelope, storage: SecureStore, account: RelayAccount) -> DecryptOutcome {
        let decision = IncomingPolicy.decide(result, context: .stored(in: storage, account: account))
        if let removal = decision.removal { removeDelivered(removal) }
        if decision.quiet { deliverQuietly = true }
        if let entry = decision.recentChat {
            RecentChatsStore.appendIncoming(conversationId: entry.conversationId, text: entry.text, sender: entry.sender)
        }
        return decision.alert.map(DecryptOutcome.show) ?? .suppress
    }

    private func removeDelivered(_ removal: NotificationRemoval) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            let stale = delivered.filter {
                removal.matches(threadIdentifier: $0.request.content.threadIdentifier,
                                messageId: $0.request.content.userInfo[Self.messageIdKey] as? String)
            }
            .map(\.request.identifier)
            if !stale.isEmpty { center.removeDeliveredNotifications(withIdentifiers: stale) }
        }
    }
}
