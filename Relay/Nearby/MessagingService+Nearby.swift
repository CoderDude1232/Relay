//
//  MessagingService+Nearby.swift
//  Relay
//
//  Messages straight from phone to phone (docs/NEARBY.md): who may be reached
//  that way, sealing a message with only the keys this phone already holds,
//  and taking one in through the same pipeline as the relay's.
//

import CryptoCore
import CryptoKit
import Foundation
import LibSignalClient
import RelayCore
import RelayKit
import SecureStorage
import SwiftProtobuf

extension MessagingService {
    // MARK: Who

    /// People we'd talk to over Bluetooth: a one-to-one chat both accepted, not
    /// blocked, not hidden by Panic Mode, and no safety number change waiting.
    /// Everyone else is a stranger to a nearby phone, like anyone we don't know.
    func peopleForNearby() -> [NearbyContact] {
        var people: [NearbyContact] = []
        // Counts only, for the debug log.
        var chats = 0, requests = 0, notAllowed = 0, keyCount = 0, noAgreement = 0
        for conversation in conversations where !conversation.isGroup {
            let peer = conversation.peerAccount
            guard people.count < 256 else { break }
            chats += 1
            // Hidden chats are left out of the counts too.
            if PanicModeManager.shared.isHidden(conversation.id) { chats -= 1; continue }
            if conversation.isRequest { requests += 1; continue }
            guard isNearbyAllowed(peer) else { notAllowed += 1; continue }
            guard let keys = try? storage.signalStore.identityKeys(address: peer), keys.count == 1 else { keyCount += 1; continue }
            guard let agreement = try? engine.identityAgreement(with: keys[0]) else { noAgreement += 1; continue }
            people.append(NearbyContact(id: peer, secret: NearbyContact.secret(fromIdentityAgreement: agreement)))
        }
        let summary = "people for Bluetooth: \(people.count) of \(chats) chats; left out: requests \(requests), not allowed or changed key \(notAllowed), not one key \(keyCount), no agreement \(noAgreement)"
        if summary != lastPeopleSummary {
            lastPeopleSummary = summary
            log.info("\(summary)")
        }
        return people
    }

    private func isNearbyAllowed(_ peer: String) -> Bool {
        !peer.isEmpty && peer != credentials.accountId && peer != noteToSelfAccount && !isRelayOfficial(peer)
            && !isBlocked(peer) && !hasUnacknowledgedSafetyNumberChange(peer)
    }

    // MARK: What

    /// What goes phone to phone: one-to-one texts without attachments, and
    /// what follows from them. The rest waits for a connection.
    private func mayGoNearby(_ content: Relay_Content_Content, to peer: String) -> Bool {
        guard content.groupID.isEmpty, let conversationId = oneToOneConversationId(withPeer: peer) else { return false }
        /// A change to one of our own messages they may not have yet goes by
        /// the relay, behind the message.
        func theyHave(_ timestamp: Int64) -> Bool {
            let row = try? storage.database.query(
                "SELECT status, is_outgoing FROM messages WHERE conversation_id = ? AND timestamp = ? ORDER BY is_outgoing DESC",
                [.text(conversationId), .integer(timestamp)]).first
            guard let row else { return false }
            return row[1].int64 == 0 || row[0].string == MessageStatus.delivered.rawValue || row[0].string == MessageStatus.read.rawValue
        }
        switch content.body {
        case .text(let text): return text.attachments.isEmpty && !text.body.hasPrefix(locationPrefix)
        case .reaction(let reaction): return theyHave(reaction.targetTimestamp)
        case .edit(let edit): return theyHave(edit.targetTimestamp)
        case .delete(let deletion): return theyHave(deletion.targetTimestamp)
        case .receipt: return true
        default: return false
        }
    }

    // MARK: Sending

    /// Sends an entry to the contact's phone if it's linked. Returns the
    /// device that confirmed storing it, or nil.
    func sendNearby(_ item: DeliveryQueue.Item) async -> UInt32? {
        guard let device = nearby.device(of: item.peer) else { return nil }
        func no(_ why: String) -> UInt32? {
            log.info("not over Bluetooth (\(item.kind.rawValue)): \(why)")
            return nil
        }
        guard isNearbyAllowed(item.peer) else { return no("person not allowed") }
        guard let content = try? Relay_Content_Content(serializedBytes: item.content), mayGoNearby(content, to: item.peer)
        else { return no("kind of message waits for a connection") }
        guard (try? requireAcknowledgedIdentity(forPeer: item.peer)) != nil else { return no("changed key") }
        guard let envelope = sealForNearby(item.content, peer: item.peer, device: device) else { return no("couldn't seal") }
        guard await nearby.send(envelope, to: item.peer) else { return no("not confirmed") }
        log.info("sent over Bluetooth (\(item.kind.rawValue))")
        return device
    }

    /// The same encryption as through the relay (sealed sender inside the
    /// post-quantum layer), using only what this phone has saved: this never
    /// touches the network. Nil if a key is missing.
    private func sealForNearby(_ content: Data, peer: String, device: UInt32) -> Data? {
        guard let certificate = savedSenderCertificate() else {
            log.warning("Bluetooth: no sender certificate")
            return nil
        }
        guard let address = try? ProtocolAddress(name: peer, deviceId: device), (try? engine.hasSession(with: address)) == true else {
            log.warning("Bluetooth: no session with their phone (device \(device))")
            return nil
        }
        let keys = peerEnvelopeKeys(peer)
        let key = keys?.keys[device]
        // A device that has had a key always gets the layer.
        if key == nil, keys?.required.contains(device) == true {
            log.warning("Bluetooth: no envelope key for their phone")
            return nil
        }
        guard let padded = try? ContentPadding.pad(content),
              // Checked before encrypting: a message that turns out too big
              // would have used up a ratchet step for nothing.
              padded.count <= 12 << 10,
              let sealed = try? engine.sealedEncrypt(padded, for: address, senderCertificate: certificate.data)
        else { return nil }
        guard let key else { return sealed }
        return try? PQEnvelope.seal(sealed, toPublicKey: key.publicKey, keyId: key.keyId)
    }

    /// A contact's phone just linked. It may be missing texts the relay took
    /// for it today, so those go again (its copy from the relay will be
    /// recognised as the same message), then whatever is queued.
    func catchUpNearby(_ peer: String) async {
        guard let conversationId = oneToOneConversationId(withPeer: peer) else { return }
        let since = Int64(Date().addingTimeInterval(-24 * 3600).timeIntervalSince1970 * 1000)
        for id in (try? storage.messages.unconfirmedTexts(in: conversationId, since: since)) ?? [] {
            guard !id.hasPrefix(Self.importedIdPrefix),
                  let message = (try? storage.messages.messages(in: conversationId, limit: 500))?.first(where: { $0.id == id }),
                  !message.body.hasPrefix("__"), !message.body.hasPrefix(Self.viewOncePrefix), !message.body.hasPrefix("call:")
            else { continue }
            let history = editHistory(of: id)
            // As first sent, then the edit: the same steps the relay has.
            guard let content = textContent(message, body: history.first?.body ?? message.body) else { continue }
            let item = DeliveryQueue.Item(id: id, peer: peer, kind: .text, messageId: id, content: content, clientTimestamp: message.timestamp)
            guard let device = await sendNearby(item) else {
                if nearby.device(of: peer) == nil { return }
                continue
            }
            // Their other devices get theirs from the relay already.
            _ = finishNearby(item, device: device)
            if let last = history.last {
                var edit = Relay_Content_Content()
                edit.edit.targetTimestamp = message.timestamp
                edit.edit.newBody = message.body
                edit.edit.timestamp = last.replacedAt
                if let data = try? edit.serializedData() {
                    _ = await sendNearby(DeliveryQueue.Item(peer: peer, kind: .control, content: data, clientTimestamp: last.replacedAt))
                }
            }
        }
        // Not `sendQueued` alone: that may be stuck behind a request to the
        // relay that's going nowhere.
        for item in (try? storage.deliveryQueue.items(for: peer)) ?? [] where item.skipDevice == nil && item.kind != .sync {
            guard let device = await sendNearby(item) else {
                if nearby.device(of: peer) == nil { return }
                continue
            }
            _ = finishNearby(item, device: device)
        }
        await sendQueued(to: peer)
    }

    /// The content of one of our stored texts, as `transmit` builds it.
    private func textContent(_ message: StoredMessage, body: String) -> Data? {
        var content = Relay_Content_Content()
        content.text.body = body
        content.text.timestamp = message.timestamp
        if let quote = message.replyTo {
            content.text.quote.targetTimestamp = quote.targetTimestamp
            content.text.quote.author = quote.author
            content.text.quote.text = quote.text
        }
        content.senderAccountID = credentials.accountId
        content.senderDeviceID = credentials.deviceId
        let seconds = conversations.first { $0.id == message.conversationId }?.disappearingSeconds ?? 0
        if seconds > 0 { content.expiresAfterMs = seconds * 1000 }
        return try? content.serializedData()
    }

    /// Something is queued that their phone doesn't have.
    func hasQueued(for peer: String) -> Bool {
        (try? storage.deliveryQueue.items(for: peer))?.contains { $0.skipDevice == nil } == true
    }

    /// Something of ours in this chat hasn't reached them yet.
    func hasUndelivered(to peer: String) -> Bool {
        if hasQueued(for: peer) { return true }
        guard let conversationId = oneToOneConversationId(withPeer: peer) else { return false }
        let since = Int64(Date().addingTimeInterval(-24 * 3600).timeIntervalSince1970 * 1000)
        return (try? storage.messages.unconfirmedTexts(in: conversationId, since: since))?.isEmpty == false
    }

    // MARK: Receiving

    /// Takes in a message from a contact's phone, through the same checks as
    /// one from the relay. True once it's stored (or was already).
    func receiveNearby(_ data: Data, from peer: String) async -> Bool {
        let previous = envelopeChain
        let task = Task { @MainActor [weak self] in
            await previous?.value
            return await self?.processNearby(data, from: peer) ?? false
        }
        envelopeChain = Task { _ = await task.value }
        return await task.value
    }

    private func processNearby(_ data: Data, from peer: String) async -> Bool {
        guard !isStopped, isNearbyAllowed(peer) else { return false }
        let envelope = IncomingEnvelope(nearbySealed: data)
        let proc = processor
        let blocked = blockedAccounts
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try proc.process(envelope, blockedAccounts: blocked)
            }.value
            if result.outcome == .stored, let messageId = result.notification?.messageId, !messageId.isEmpty {
                nearby.mark(messageId: messageId)
            }
            await applyProcessed(result, outerSender: "", live: true)
            return true
        } catch {
            // Not confirmed, so they send it through the relay as well.
            log.warning("couldn't take in a message over Bluetooth: \(error)")
            return false
        }
    }

    // MARK: The sender certificate

    /// The relay's signed statement of who we are, which every sealed message
    /// carries. Kept in the encrypted database: without it a phone that starts
    /// with no connection couldn't send over Bluetooth.
    struct SavedCertificate: Codable {
        let data: Data
        let expiresAt: Int64
        let renewAfter: Date
    }

    private static let certificateKey = "sender-certificate"

    /// Nil if there's none, or it's about to lapse.
    func savedSenderCertificate() -> SavedCertificate? {
        if cachedSenderCert == nil {
            guard let stored = (try? storage.database.query("SELECT value FROM kv WHERE key = ?", [.text(Self.certificateKey)])
                .first?.first?.data) ?? nil else { return nil }
            cachedSenderCert = try? JSONDecoder().decode(SavedCertificate.self, from: stored)
        }
        guard let saved = cachedSenderCert, saved.expiresAt > Int64(Date().timeIntervalSince1970 * 1000) + 300_000 else { return nil }
        return saved
    }

    func saveSenderCertificate(_ fetched: (certificate: Data, expiresAt: Int64)?) {
        guard let fetched else {
            cachedSenderCert = nil
            try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text(Self.certificateKey)])
            return
        }
        let expires = Date(timeIntervalSince1970: Double(fetched.expiresAt) / 1000)
        let saved = SavedCertificate(data: fetched.certificate, expiresAt: fetched.expiresAt,
                                     // Never later than a day before it lapses, as before.
                                     renewAfter: min(Date().addingTimeInterval(86_400), expires.addingTimeInterval(-86_400)))
        cachedSenderCert = saved
        if let data = try? JSONEncoder().encode(saved) {
            try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                      [.text(Self.certificateKey), .blob(data)])
        }
    }
}
