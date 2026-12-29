//
//  MessagingService+Delivery.swift
//  Relay
//
//  Sends what's in the delivery queue (SecureStorage's DeliveryQueue) by the
//  best route there is: straight to the other phone over Bluetooth, through
//  the relay, or through the relay by way of a nearby phone. An entry is saved
//  before the first try and removed once it's gone, so it survives the app
//  closing, and goes by itself when a route appears.
//

import CryptoCore
import Foundation
import RelayCore
import RelayKit
import SecureStorage

/// No way to the relay right now: nothing was tried.
struct NoRouteError: Error {}

extension MessagingService {
    /// Texts give up after a day, so one never goes out long after the moment
    /// it was written for. Edits, receipts and the like wait a week.
    private static let textGiveUp: TimeInterval = 24 * 3600
    private static let otherGiveUp: TimeInterval = 7 * 24 * 3600

    // MARK: Adding

    /// Sends a text to one person, or leaves it queued. True if it went;
    /// throws if it can't go at all (their safety number changed, say).
    func deliverText(_ content: Data, messageId: String, toPeer peer: String, timestamp: Int64) async throws -> Bool {
        let item = DeliveryQueue.Item(id: messageId, peer: peer, kind: .text, messageId: messageId,
                                      content: content, clientTimestamp: timestamp)
        try storage.deliveryQueue.add(item)
        return try await attempt(item)
    }

    /// Sends an edit, unsend, reaction, receipt or sync copy, or leaves it queued.
    func deliver(_ item: DeliveryQueue.Item) async {
        do {
            try storage.deliveryQueue.add(item)
            _ = try await attempt(item)
        } catch {
            log.debug("control send skipped: \(error)")
        }
    }

    /// First try. Goes straight out unless older entries are waiting for the
    /// same person, which go first.
    private func attempt(_ item: DeliveryQueue.Item) async throws -> Bool {
        let older = ((try? storage.deliveryQueue.items(for: item.peer)) ?? [])
            .prefix { $0.id != item.id }.contains { $0.skipDevice == nil && !deliveriesInFlight.contains($0.id) }
        if older {
            await sendQueued(to: item.peer)
            return try !storage.deliveryQueue.contains(id: item.id)
        }
        do {
            try await send(item)
            return true
        } catch where Self.isTransientSendError(error) {
            return false
        } catch {
            try? storage.deliveryQueue.remove(id: item.id)
            throw error
        }
    }

    // MARK: Working through the queue

    /// Tries everything waiting, for everyone.
    func sendEverythingQueued() {
        expireQueued()
        for peer in (try? storage.deliveryQueue.peers()) ?? [] {
            Task { await sendQueued(to: peer) }
        }
    }

    /// Sends what's waiting for one person, in order, until something can't go.
    func sendQueued(to peer: String) async {
        guard peersBeingSent.insert(peer).inserted else {
            peersToSendAgain.insert(peer)
            return
        }
        defer { peersBeingSent.remove(peer) }
        repeat {
            peersToSendAgain.remove(peer)
            for item in (try? storage.deliveryQueue.items(for: peer)) ?? [] where !deliveriesInFlight.contains(item.id) {
                // Unsent or deleted while an earlier one was going.
                guard (try? storage.deliveryQueue.contains(id: item.id)) == true else { continue }
                do {
                    try await send(item)
                } catch where Self.isTransientSendError(error) {
                    // Still no route: the rest would fail too. Anything else
                    // is about this one entry, which mustn't hold up the others.
                    // With their phone linked, a later one may still go over Bluetooth
                    // when this one can't (a profile update, say).
                    if nearby.device(of: peer) != nil { continue }
                    if error is NoRouteError || error is URLError || error is RelayAPIError { break }
                } catch let error as SafetyNumberChangedError {
                    // Kept, not sent, until the new key is confirmed by the
                    // directory or accepted; then `identityAcknowledged` tries
                    // again. The same as a message waiting for a sign-in.
                    log.info("queued sends held: changed key")
                    if item.kind == .text { noteBlockedSafetyWarning(peer: error.peer) }
                    break
                } catch {
                    try? storage.deliveryQueue.remove(id: item.id)
                    if let messageId = item.messageId, item.skipDevice == nil, let conversationId = conversationId(ofMessage: messageId) {
                        noteSendFailed(error, messageId: messageId, conversationId: conversationId)
                        refreshConversations()
                        refreshActiveMessages(ifShowing: conversationId)
                    }
                }
            }
        } while peersToSendAgain.contains(peer)
    }

    private func expireQueued() {
        _ = try? storage.deliveryQueue.expire(texts: false, before: Date().addingTimeInterval(-Self.otherGiveUp))
        let old = (try? storage.deliveryQueue.expire(texts: true, before: Date().addingTimeInterval(-Self.textGiveUp))) ?? []
        // One the other phone already has (`skipDevice`) isn't a failure.
        for item in old where item.skipDevice == nil {
            guard let messageId = item.messageId else { continue }
            try? storage.messages.updateStatus(messageId: messageId, status: .failed)
            if let conversationId = conversationId(ofMessage: messageId) { refreshActiveMessages(ifShowing: conversationId) }
        }
        if !old.isEmpty { refreshConversations() }
    }

    private func conversationId(ofMessage id: String) -> String? {
        (try? storage.database.query("SELECT conversation_id FROM messages WHERE id = ?", [.text(id)]).first?.first?.string) ?? nil
    }

    // MARK: One entry

    /// Sends one entry and removes it, or throws and leaves it.
    private func send(_ item: DeliveryQueue.Item) async throws {
        deliveriesInFlight.insert(item.id)
        defer { deliveriesInFlight.remove(item.id) }
        guard !isBlocked(item.peer) else {
            try storage.deliveryQueue.remove(id: item.id)
            return
        }

        var item = item
        if item.skipDevice == nil, item.kind != .sync, let device = await sendNearby(item) {
            guard finishNearby(item, device: device) else { return }
            item.skipDevice = device
        }

        do {
            guard nearby.hasServer else { throw NoRouteError() }
            switch item.kind {
            case .sync:
                try await sendSyncCopy(item.content, timestamp: item.clientTimestamp)
            case .text, .control, .receipt:
                try await sendContent(item.content, toPeer: item.peer, clientTimestamp: item.clientTimestamp,
                                      silent: item.kind == .receipt, skipping: item.skipDevice)
            }
        } catch {
            // Their phone has it; what's left is copies for their other
            // devices, which wait in the queue without holding anything up.
            if item.skipDevice != nil {
                if !Self.isTransientSendError(error) { try? storage.deliveryQueue.remove(id: item.id) }
                return
            }
            // It went over Bluetooth while this was failing.
            if (try? storage.deliveryQueue.contains(id: item.id)) == false { return }
            throw error
        }
        try storage.deliveryQueue.remove(id: item.id)
        if let messageId = item.messageId {
            try storage.messages.markSent(messageId: messageId)
            showStatusChange(of: messageId)
        }
    }

    /// Records that a contact's phone has an entry. True if their other
    /// devices still need it from the relay.
    func finishNearby(_ item: DeliveryQueue.Item, device: UInt32) -> Bool {
        if let messageId = item.messageId {
            try? storage.messages.markDelivered(messageId: messageId)
            nearby.mark(messageId: messageId)
            showStatusChange(of: messageId)
        }
        let others = knownDevices(ofPeer: item.peer).contains { $0.id != device && !($0.mailboxId ?? "").isEmpty }
        guard others, (try? storage.deliveryQueue.contains(id: item.id)) == true else {
            try? storage.deliveryQueue.remove(id: item.id)
            return false
        }
        var rest = item
        rest.skipDevice = device
        try? storage.deliveryQueue.add(rest)
        return true
    }

    private func showStatusChange(of messageId: String) {
        guard let conversationId = conversationId(ofMessage: messageId) else { return }
        refreshConversations()
        refreshActiveMessages(ifShowing: conversationId)
    }
}
