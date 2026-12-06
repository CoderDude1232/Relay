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
import os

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
    /// A stored queue that no longer decodes is moved here (plus a timestamp)
    /// rather than overwritten.
    static let unreadablePrefix = "outbox.queue.unreadable."
    static let legacyPendingKey = "send.pending"
    static let legacyDeliveredPrefix = "groupsent:"
    static let legacyScheduledPrefix = "sched:"
    /// Older builds kept the newest 200 pending ids.
    nonisolated static let maxAutoResend = 200

    typealias Change = (inout OutboxQueueState) -> Void

    private let storage: OutboxStorage
    private let log = Logger(subsystem: "com.relaytextingapp.Relay", category: "outbox")
    /// The stored queue; nil until a load succeeds. Nothing is written to
    /// `outbox.queue` before then, so a failed read can't clobber it.
    private var loaded: OutboxQueueState?
    /// While not loaded: changes made since, kept in memory and replayed onto
    /// the stored queue once it loads.
    private var unsaved: [Change] = []
    private var overlay = OutboxQueueState()

    init(storage: OutboxStorage) {
        self.storage = storage
        load()
    }

    /// The queue as it stands; retries the load first if it failed before.
    var state: OutboxQueueState {
        load()
        return loaded ?? overlay
    }

    // MARK: Messages

    var autoResendIds: [String] { state.messages.filter(\.autoResend).map(\.messageId) }

    func delivered(_ messageId: String) -> Set<String> {
        Set(state.messages.first { $0.messageId == messageId }?.delivered ?? [])
    }

    /// Started (or restarted) sending: resend it if it's cut off.
    func begin(_ messageId: String) {
        change { $0.begin(messageId) }
    }

    func setDelivered(_ members: Set<String>, for messageId: String) {
        change { $0.setDelivered(members, for: messageId) }
    }

    /// Delivered everywhere, or gone.
    func finish(_ messageId: String) {
        change { $0.finish(messageId) }
    }

    /// Failed for good: no more automatic resends. Retry still skips members
    /// already reached.
    func stopAutoResend(_ messageId: String) {
        change { $0.stopAutoResend(messageId) }
    }

    // MARK: Scheduled

    var scheduled: [ScheduledSend] { state.scheduled.sorted { $0.scheduledAt < $1.scheduledAt } }

    func schedule(_ message: ScheduledSend) {
        change { state in
            state.scheduled.removeAll { $0.id == message.id }
            state.scheduled.append(message)
        }
    }

    func cancelScheduled(_ id: String) {
        change { $0.scheduled.removeAll { $0.id == id } }
    }

    // MARK: Persistence

    private func change(_ change: @escaping Change) {
        load()
        if loaded != nil {
            change(&loaded!)
            save()
        } else {
            change(&overlay)
            unsaved.append(change)
        }
    }

    /// Reads the stored queue. A read error leaves it unloaded (retried on the
    /// next access); legacy state migrates only when the key is truly absent.
    private func load() {
        guard loaded == nil else { return }
        do {
            var state: OutboxQueueState
            var needsSave = !unsaved.isEmpty
            var migrated = false
            if let data = try storage.data(forKey: Self.storageKey) {
                if let decoded = try? JSONDecoder().decode(OutboxQueueState.self, from: data) {
                    state = decoded
                } else {
                    try setAside(data)
                    state = OutboxQueueState()
                    needsSave = true
                }
            } else {
                state = try Self.migrateLegacy(storage)
                needsSave = true
                migrated = true
            }
            for change in unsaved { change(&state) }
            loaded = state
            unsaved = []
            overlay = OutboxQueueState()
            if needsSave { save() }
            if migrated { removeLegacy() }
        } catch {
            log.error("outbox queue load failed (\(String(describing: type(of: error)), privacy: .public)); will retry")
        }
    }

    /// Moves an undecodable stored queue to its own key, checked by reading it back.
    private func setAside(_ data: Data) throws {
        let key = Self.unreadablePrefix + String(Int(Date().timeIntervalSince1970))
        storage.setData(data, forKey: key)
        guard try storage.data(forKey: key) == data else { throw OutboxQueueError.setAsideFailed }
        log.error("outbox queue didn't decode; set aside (\(data.count, privacy: .public) bytes)")
    }

    private func save() {
        guard let loaded, let data = try? JSONEncoder().encode(loaded) else { return }
        storage.setData(data, forKey: Self.storageKey)
    }

    private static func migrateLegacy(_ storage: OutboxStorage) throws -> OutboxQueueState {
        var state = OutboxQueueState()
        let pending = try storage.data(forKey: legacyPendingKey)
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        for id in pending where !state.messages.contains(where: { $0.messageId == id }) {
            state.messages.append(QueuedMessage(messageId: id))
        }
        for key in try storage.keys(withPrefix: legacyDeliveredPrefix) {
            let id = String(key.dropFirst(legacyDeliveredPrefix.count))
            let members = try storage.data(forKey: key)
                .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            guard !id.isEmpty, !members.isEmpty else { continue }
            if let i = state.messages.firstIndex(where: { $0.messageId == id }) {
                state.messages[i].delivered = members.sorted()
            } else {
                state.messages.append(QueuedMessage(messageId: id, delivered: members.sorted(), autoResend: false))
            }
        }
        for key in try storage.keys(withPrefix: legacyScheduledPrefix) {
            guard let data = try storage.data(forKey: key),
                  let message = try? JSONDecoder().decode(ScheduledSend.self, from: data) else { continue }
            state.scheduled.append(message)
        }
        return state
    }

    /// Only once the new queue reads back, so a crash or failed write in
    /// between loses nothing.
    private func removeLegacy() {
        do {
            guard try storage.data(forKey: Self.storageKey) != nil else { return }
            let keys = try storage.keys(withPrefix: Self.legacyDeliveredPrefix)
                + storage.keys(withPrefix: Self.legacyScheduledPrefix)
            storage.setData(nil, forKey: Self.legacyPendingKey)
            for key in keys { storage.setData(nil, forKey: key) }
        } catch {
            log.error("legacy send state not removed (\(String(describing: type(of: error)), privacy: .public))")
        }
    }
}

enum OutboxQueueError: Error {
    case setAsideFailed
}

extension OutboxQueueState {
    mutating func begin(_ messageId: String) {
        if let i = index(of: messageId) {
            var entry = messages.remove(at: i)
            entry.autoResend = true
            messages.append(entry)
        } else {
            messages.append(QueuedMessage(messageId: messageId))
        }
        capAutoResend()
    }

    mutating func setDelivered(_ members: Set<String>, for messageId: String) {
        if let i = index(of: messageId) {
            messages[i].delivered = members.sorted()
        } else {
            messages.append(QueuedMessage(messageId: messageId, delivered: members.sorted(), autoResend: false))
        }
    }

    mutating func finish(_ messageId: String) {
        guard let i = index(of: messageId) else { return }
        messages.remove(at: i)
    }

    mutating func stopAutoResend(_ messageId: String) {
        guard let i = index(of: messageId) else { return }
        if messages[i].delivered.isEmpty {
            messages.remove(at: i)
        } else {
            messages[i].autoResend = false
        }
    }

    private func index(of messageId: String) -> Int? {
        messages.firstIndex { $0.messageId == messageId }
    }

    private mutating func capAutoResend() {
        var excess = messages.filter(\.autoResend).count - OutboxQueue.maxAutoResend
        guard excess > 0 else { return }
        messages = messages.compactMap { entry in
            guard excess > 0, entry.autoResend else { return entry }
            excess -= 1
            if entry.delivered.isEmpty { return nil }
            var kept = entry
            kept.autoResend = false
            return kept
        }
    }
}
