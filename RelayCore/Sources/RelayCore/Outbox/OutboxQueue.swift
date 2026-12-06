//
//  OutboxQueue.swift
//  RelayCore
//
//  The Outbox's durable state: chat messages not yet delivered (with the
//  group members each has reached) and scheduled messages. One JSON value in
//  kv `outbox.queue`. Older builds kept this in three places (`send.pending`,
//  `groupsent:<id>`, `sched:<id>`); the first load moves them here.
//

import Foundation

/// A message set to send later. The JSON shape matches the `sched:<id>` rows
/// older builds stored.
public struct ScheduledSend: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let conversationId: String
    public let body: String
    /// Unix seconds.
    public let scheduledAt: Double

    public init(id: String, conversationId: String, body: String, scheduledAt: Double) {
        self.id = id
        self.conversationId = conversationId
        self.body = body
        self.scheduledAt = scheduledAt
    }
}

/// A chat message the Outbox started sending and hasn't finished.
struct QueuedMessage: Codable, Equatable {
    let messageId: String
    /// Group members it already reached, skipped when it's sent again.
    var delivered: [String] = []
    /// Resent by itself once the relay is back. Off after a failure resending
    /// can't fix; the entry then only remembers `delivered` for Retry.
    var autoResend: Bool = true
}

struct OutboxQueueState: Codable, Equatable {
    var version = 1
    /// Oldest first.
    var messages: [QueuedMessage] = []
    var scheduled: [ScheduledSend] = []
}

@MainActor
final class OutboxQueue {
    static let storageKey = "outbox.queue"
    static let legacyPendingKey = "send.pending"
    static let legacyDeliveredPrefix = "groupsent:"
    static let legacyScheduledPrefix = "sched:"
    /// Older builds kept the newest 200 pending ids.
    static let maxAutoResend = 200

    private let storage: OutboxStorage
    private(set) var state: OutboxQueueState

    init(storage: OutboxStorage) {
        self.storage = storage
        if let data = storage.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(OutboxQueueState.self, from: data) {
            state = decoded
        } else {
            state = Self.migrateLegacy(storage)
            save()
            Self.removeLegacy(storage)
        }
    }

    // MARK: Messages

    var autoResendIds: [String] { state.messages.filter(\.autoResend).map(\.messageId) }

    func delivered(_ messageId: String) -> Set<String> {
        Set(state.messages.first { $0.messageId == messageId }?.delivered ?? [])
    }

    /// Started (or restarted) sending: resend it if it's cut off.
    func begin(_ messageId: String) {
        if let i = index(of: messageId) {
            var entry = state.messages.remove(at: i)
            entry.autoResend = true
            state.messages.append(entry)
        } else {
            state.messages.append(QueuedMessage(messageId: messageId))
        }
        capAutoResend()
        save()
    }

    func setDelivered(_ members: Set<String>, for messageId: String) {
        if let i = index(of: messageId) {
            state.messages[i].delivered = members.sorted()
        } else {
            state.messages.append(QueuedMessage(messageId: messageId, delivered: members.sorted(), autoResend: false))
        }
        save()
    }

    /// Delivered everywhere, or gone.
    func finish(_ messageId: String) {
        guard let i = index(of: messageId) else { return }
        state.messages.remove(at: i)
        save()
    }

    /// Failed for good: no more automatic resends. Retry still skips members
    /// already reached.
    func stopAutoResend(_ messageId: String) {
        guard let i = index(of: messageId) else { return }
        if state.messages[i].delivered.isEmpty {
            state.messages.remove(at: i)
        } else {
            state.messages[i].autoResend = false
        }
        save()
    }

    private func index(of messageId: String) -> Int? {
        state.messages.firstIndex { $0.messageId == messageId }
    }

    private func capAutoResend() {
        var excess = state.messages.filter(\.autoResend).count - Self.maxAutoResend
        guard excess > 0 else { return }
        state.messages = state.messages.compactMap { entry in
            guard excess > 0, entry.autoResend else { return entry }
            excess -= 1
            if entry.delivered.isEmpty { return nil }
            var kept = entry
            kept.autoResend = false
            return kept
        }
    }

    // MARK: Scheduled

    var scheduled: [ScheduledSend] { state.scheduled.sorted { $0.scheduledAt < $1.scheduledAt } }

    func schedule(_ message: ScheduledSend) {
        state.scheduled.removeAll { $0.id == message.id }
        state.scheduled.append(message)
        save()
    }

    func cancelScheduled(_ id: String) {
        state.scheduled.removeAll { $0.id == id }
        save()
    }

    // MARK: Persistence

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        storage.setData(data, forKey: Self.storageKey)
    }

    private static func migrateLegacy(_ storage: OutboxStorage) -> OutboxQueueState {
        var state = OutboxQueueState()
        let pending = storage.data(forKey: legacyPendingKey)
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        for id in pending where !state.messages.contains(where: { $0.messageId == id }) {
            state.messages.append(QueuedMessage(messageId: id))
        }
        for key in storage.keys(withPrefix: legacyDeliveredPrefix) {
            let id = String(key.dropFirst(legacyDeliveredPrefix.count))
            let members = storage.data(forKey: key)
                .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            guard !id.isEmpty, !members.isEmpty else { continue }
            if let i = state.messages.firstIndex(where: { $0.messageId == id }) {
                state.messages[i].delivered = members.sorted()
            } else {
                state.messages.append(QueuedMessage(messageId: id, delivered: members.sorted(), autoResend: false))
            }
        }
        for key in storage.keys(withPrefix: legacyScheduledPrefix) {
            guard let data = storage.data(forKey: key),
                  let message = try? JSONDecoder().decode(ScheduledSend.self, from: data) else { continue }
            state.scheduled.append(message)
        }
        return state
    }

    /// Only after the new queue is saved, so a crash in between loses nothing.
    private static func removeLegacy(_ storage: OutboxStorage) {
        guard storage.data(forKey: storageKey) != nil else { return }
        storage.setData(nil, forKey: legacyPendingKey)
        for key in storage.keys(withPrefix: legacyDeliveredPrefix) + storage.keys(withPrefix: legacyScheduledPrefix) {
            storage.setData(nil, forKey: key)
        }
    }
}
