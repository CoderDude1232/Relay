//
//  Outbox.swift
//  RelayCore
//
//  Everything that leaves this device goes through here. Callers say what
//  they send (`OutgoingKind`) and to whom (`OutboxRecipient`); the Outbox
//  picks the delivery flags, seals every send, fans out per device and
//  re-fetches bundles when a device was rotated, mirrors copies to our other
//  devices in order, and keeps chat messages in a durable queue until they
//  are delivered, resending ones a dropped connection cut off.
//

import Foundation
import Observation
import OSLog
import RelayKit
import SecureStorage

@MainActor
@Observable
public final class Outbox {
    /// A message still inside its undo window.
    public struct UndoableSend: Equatable, Sendable {
        public let messageId: String
        public let conversationId: String
        public let deadline: Date
    }

    /// The message still inside its undo window, if any.
    public private(set) var undoableSend: UndoableSend?

    /// Set by the owner once it can hand itself over. Weak: the owner holds
    /// the Outbox.
    @ObservationIgnored public weak var sessions: (any OutboxSessions)?
    @ObservationIgnored public weak var source: (any OutboxMessageSource)?
    /// Background time for a sync copy, so it isn't stranded when the app is
    /// suspended. Returns the call that ends it.
    @ObservationIgnored public var beginBackgroundActivity: (String) -> (() -> Void) = { _ in {} }
    /// How long after a dropped send the queue is retried by itself; nil
    /// leaves it to `resendPending()` (on reconnect).
    @ObservationIgnored public var transientResendDelay: Duration? = .seconds(15)

    @ObservationIgnored private let transport: any OutboxTransport
    @ObservationIgnored private let storage: any OutboxStorage
    @ObservationIgnored private let queue: OutboxQueue
    @ObservationIgnored private let ownAccount: String
    @ObservationIgnored private let ownDeviceId: UInt32
    @ObservationIgnored private var undoneSends: Set<String> = []
    /// Automatic resends this run, by message id.
    @ObservationIgnored private var autoResendAttempts: [String: Int] = [:]
    @ObservationIgnored private var isResending = false
    /// The last sync copy queued; each waits for the one before, so they
    /// arrive in order (an unsend can't overtake its message).
    @ObservationIgnored private var syncSendTail: Task<Void, Never>?
    /// When our own device list was last fetched for sync copies.
    @ObservationIgnored private var ownDevicesRefreshedAt: Date?
    @ObservationIgnored private let log = Logger(subsystem: "com.relaytextingapp.Relay", category: "outbox")

    /// Automatic resends stop after this many tries per run, or once a
    /// message is a day old, so nothing goes out long after it was written.
    static let maxAutoResendAttempts = 5
    static let autoResendWindow: TimeInterval = 24 * 3600
    /// Own device list refresh for sync copies (catches newly linked devices).
    static let ownDevicesRefreshInterval: TimeInterval = 300

    /// Loads the queue, moving the state older builds kept elsewhere in kv.
    public init(transport: any OutboxTransport, storage: any OutboxStorage, ownAccount: String, ownDeviceId: UInt32) {
        self.transport = transport
        self.storage = storage
        self.ownAccount = ownAccount
        self.ownDeviceId = ownDeviceId
        self.queue = OutboxQueue(storage: storage)
    }

    // MARK: - Sending

    /// Sends `content` to `recipient`. Only `.peer` and `.group` throw:
    /// `.members` and `.conversation` log failures, and `.ownDevices` queues
    /// the copy behind earlier ones and returns at once.
    public func send(
        _ content: Relay_Content_Content, _ kind: OutgoingKind, to recipient: OutboxRecipient, timestamp: Int64
    ) async throws {
        try await send(content, kind, to: recipient, timestamp: timestamp, messageId: nil)
    }

    /// A chat message: durable until delivered. `build` composes it (uploads
    /// included) and says who it goes to; it runs again on a resend. A send
    /// cut off by the network is resent by itself; one refused for good isn't.
    public func sendMessage(
        id messageId: String, timestamp: Int64,
        build: () async throws -> (Relay_Content_Content, OutboxRecipient)
    ) async throws {
        queue.begin(messageId)
        do {
            let (content, recipient) = try await build()
            try await send(content, .message, to: recipient, timestamp: timestamp, messageId: messageId)
            queue.finish(messageId)
        } catch {
            if isTransient(error) {
                scheduleResend()
            } else {
                queue.stopAutoResend(messageId)
            }
            throw error
        }
    }

    private func send(
        _ content: Relay_Content_Content, _ kind: OutgoingKind, to recipient: OutboxRecipient,
        timestamp: Int64, messageId: String?
    ) async throws {
        let policy = kind.policy(for: recipient)
        switch recipient {
        case .peer(let account):
            try await sendToPeer(try content.serializedData(), account: account, policy: policy)
        case .members(let accounts):
            guard let data = try? content.serializedData() else { return }
            for account in accounts {
                do {
                    try await sendToPeer(data, account: account, policy: policy)
                } catch {
                    log.debug("send to member skipped: \(Self.describe(error), privacy: .public)")
                }
            }
        case .group(let group):
            try await fanOut(content, to: group, messageId: messageId)
        case .conversation(let chat):
            var content = content
            if let groupId = chat.groupId { content.groupID = groupId }
            try await send(content, kind, to: .members(chat.members), timestamp: timestamp, messageId: nil)
            if !policy.ephemeral {
                queueSyncCopy(content, syncRecipient: chat.syncRecipient, timestamp: timestamp)
            }
        case .ownDevices(let syncRecipient):
            queueSyncCopy(content, syncRecipient: syncRecipient, timestamp: timestamp)
        }
    }

    // MARK: Peers

    /// Sealed to every device of `account`. Fails closed: without an access
    /// key a send would name us to the relay.
    private func sendToPeer(_ plaintext: Data, account: String, policy: DeliveryPolicy) async throws {
        let sessions = try requireSessions()
        if policy.checksIdentity {
            try sessions.requireAcknowledgedIdentity(of: account)
        }
        // Pad ephemeral frames too, so size doesn't reveal the message kind.
        let padded = try ContentPadding.pad(plaintext)
        guard await recipientSupportsSealed(account) else {
            throw OutboxError.recipientCannotReceivePrivately
        }
        try await sendSealed(padded, to: account, policy: policy)
    }

    /// True once we know their access key; fetches the bundle once if needed.
    private func recipientSupportsSealed(_ account: String) async -> Bool {
        guard let sessions else { return false }
        if sessions.accessKey(for: account) != nil { return true }
        try? await sessions.refreshDevices(of: account)
        return sessions.accessKey(for: account) != nil
    }

    /// Sealed sends get no device-mismatch verdict, so this relies on the
    /// local device list (kept current by device-list changes and bundle
    /// refreshes). A 403 usually means a rotated mailbox or access key:
    /// refresh once and retry only the devices that failed.
    private func sendSealed(_ padded: Data, to account: String, policy: DeliveryPolicy) async throws {
        let sessions = try requireSessions()
        let certificate = try await sessions.senderCertificate()
        if sessions.accessKey(for: account) == nil {
            try await sessions.refreshDevices(of: account)
        }
        guard sessions.accessKey(for: account) != nil else {
            throw RelayAPIError.http(status: 403, message: "recipient has not enabled sealed sender")
        }
        let devices = try await knownMailboxDevices(of: account)
        var failed = try await sealedPass(padded, to: account, devices: devices, certificate: certificate, policy: policy)
        guard !failed.isEmpty else { return }

        try await sessions.refreshDevices(of: account)
        let failedIds = Set(failed.map(\.id))
        let retryDevices = try await knownMailboxDevices(of: account).filter { failedIds.contains($0.id) }
        failed = try await sealedPass(padded, to: account, devices: retryDevices, certificate: certificate, policy: policy)
        if !failed.isEmpty {
            throw RelayAPIError.http(status: 403, message: "sealed delivery rejected")
        }
    }

    /// Returns the devices that got a retryable 403; other errors throw.
    private func sealedPass(
        _ padded: Data, to account: String, devices: [OutboxDevice], certificate: Data, policy: DeliveryPolicy
    ) async throws -> [OutboxDevice] {
        let sessions = try requireSessions()
        // Re-read each pass so a refresh in between takes effect.
        guard let accessKey = sessions.accessKey(for: account) else { return devices }
        var failed: [OutboxDevice] = []
        for device in devices {
            guard let mailboxId = device.mailboxId, !mailboxId.isEmpty else { continue }
            let address = DeviceAddress(account: account, deviceId: device.id)
            if !(try sessions.hasSession(with: address)) {
                try await sessions.refreshDevices(of: account)
            }
            let sealed = try sessions.sealedEncrypt(padded, for: address, senderCertificate: certificate)
            do {
                try await transport.sendSealed(mailboxId: mailboxId, content: sealed, accessKey: accessKey, policy: policy)
            } catch let RelayAPIError.http(status, _) where status == 403 {
                failed.append(device)
            }
        }
        return failed
    }

    private func knownMailboxDevices(of account: String) async throws -> [OutboxDevice] {
        let sessions = try requireSessions()
        var devices = sessions.knownDevices(of: account)
        if devices.isEmpty || devices.contains(where: { ($0.mailboxId ?? "").isEmpty }) {
            try await sessions.refreshDevices(of: account)
            devices = sessions.knownDevices(of: account)
        }
        guard !devices.isEmpty, !devices.contains(where: { ($0.mailboxId ?? "").isEmpty }) else {
            throw RelayAPIError.malformedResponse
        }
        return devices
    }

    // MARK: Groups

    /// One member failing doesn't stop the others. With a message id, the
    /// members reached are kept so a retry doesn't send them a duplicate.
    private func fanOut(_ content: Relay_Content_Content, to group: OutboxGroup, messageId: String?) async throws {
        try await distributeSenderKeyIfNeeded(group)
        await source?.willSendToGroup(group)

        var delivered = messageId.map { queue.delivered($0) } ?? []
        let targets = group.members.filter { $0 != ownAccount && !delivered.contains($0) }
        let pairwise = OutgoingKind.message.policy(for: .peer(""))
        // Encrypt once with the sender key, then seal that ciphertext per
        // device: the relay still learns neither the sender nor that these
        // deliveries are one group send. A member we can't reach this way (no
        // access key, missing identity, stale mailbox) gets the pairwise send.
        let payload = try content.serializedData()
        let fastPath = try? await sealedGroupFanOut(payload, group: group, members: targets)
        var firstError: Error?
        for member in targets {
            if fastPath?.contains(member) == true {
                delivered.insert(member)
                continue
            }
            do {
                try await sendToPeer(payload, account: member, policy: pairwise)
                delivered.insert(member)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError {
            if let messageId { queue.setDelivered(delivered, for: messageId) }
            throw firstError
        }
    }

    /// Sealed-sender group fan-out. Returns the members every device of whom
    /// accepted the message.
    private func sealedGroupFanOut(_ payload: Data, group: OutboxGroup, members: [String]) async throws -> Set<String> {
        guard let distributionId = UUID(uuidString: group.distributionId), !members.isEmpty else { return [] }
        let sessions = try requireSessions()
        let certificate = try await sessions.senderCertificate()
        var routes: [(member: String, mailbox: String, accessKey: Data, address: DeviceAddress)] = []
        var skipped = Set<String>()
        for member in members {
            do {
                if sessions.accessKey(for: member) == nil { try await sessions.refreshDevices(of: member) }
                guard let accessKey = sessions.accessKey(for: member) else { skipped.insert(member); continue }
                let devices = try await knownMailboxDevices(of: member)
                guard !devices.isEmpty else { skipped.insert(member); continue }
                for device in devices {
                    guard let mailbox = device.mailboxId, !mailbox.isEmpty else { skipped.insert(member); continue }
                    let address = DeviceAddress(account: member, deviceId: device.id)
                    guard try sessions.hasSession(with: address) else { skipped.insert(member); continue }
                    routes.append((member, mailbox, accessKey, address))
                }
            } catch {
                skipped.insert(member)
            }
        }
        routes.removeAll { skipped.contains($0.member) }
        guard !routes.isEmpty else { return [] }

        let blobs = try sessions.sealedGroupEncrypt(
            try ContentPadding.pad(payload), distributionId: distributionId,
            senderCertificate: certificate, recipients: routes.map(\.address)
        )
        let policy = OutgoingKind.message.policy(for: .group(group))
        var failed = skipped
        for (route, blob) in zip(routes, blobs) where !failed.contains(route.member) {
            do {
                try await transport.sendSealed(mailboxId: route.mailbox, content: blob, accessKey: route.accessKey, policy: policy)
            } catch {
                failed.insert(route.member)
            }
        }
        // A member with a failed device falls back to the pairwise path, which
        // re-sends to all of their devices; duplicates are dropped by id.
        return Set(routes.map(\.member)).subtracting(failed)
    }

    /// Sends our sender key to members who lack it (a new group, a new
    /// member). Group messages do this by themselves first.
    public func distributeSenderKey(to group: OutboxGroup) async throws {
        try await distributeSenderKeyIfNeeded(group)
    }

    /// Our device list changed (a device was linked): the next sync copy
    /// fetches it again.
    public func ownDevicesChanged() {
        ownDevicesRefreshedAt = nil
    }

    /// Sends our SKDM to members who lack it for the current distribution id,
    /// and again when a member's device list changes (a new device has no
    /// sender key yet). Tracked in kv as "member:deviceIds" per epoch.
    private func distributeSenderKeyIfNeeded(_ group: OutboxGroup) async throws {
        guard let distributionId = UUID(uuidString: group.distributionId) else { return }
        let sessions = try requireSessions()
        let key = "skdm:\(group.id):\(group.distributionId)"
        let deviceKey: (String) -> String = { member in
            member + ":" + sessions.knownDevices(of: member).map { String($0.id) }.sorted().joined(separator: ",")
        }
        var sent = Set(loadStringArray(key))
        let targets = group.members.filter { $0 != ownAccount && !sent.contains(deviceKey($0)) }
        guard !targets.isEmpty else { return }

        var content = Relay_Content_Content()
        content.senderKeyDistribution.data = try sessions.senderKeyDistributionMessage(distributionId: distributionId)
        content.senderKeyDistribution.distributionID = group.distributionId
        content.groupID = group.id
        let data = try content.serializedData()
        // The group message after it wakes them.
        let policy = OutgoingKind.quietUpdate.policy(for: .peer(""))
        for member in targets {
            do {
                try await sendToPeer(data, account: member, policy: policy)
                sent.insert(deviceKey(member))
            } catch {
                log.warning("SKDM send failed: \(Self.describe(error), privacy: .public)")
            }
        }
        saveStringArray(key, Array(sent))
    }

    // MARK: Own devices

    /// Sends a copy to our other devices straight away, so a chat open on
    /// another device shows the message as soon as it's sent. Copies go in
    /// order.
    private func queueSyncCopy(_ content: Relay_Content_Content, syncRecipient: String, timestamp: Int64) {
        let previous = syncSendTail
        syncSendTail = Task { @MainActor [weak self] in
            let end = self?.beginBackgroundActivity("relay-sync-copy")
            defer { end?() }
            await previous?.value
            await self?.sendSyncCopy(content, syncRecipient: syncRecipient, timestamp: timestamp)
        }
    }

    /// Best effort. Skips the identity acknowledgement check (own devices are
    /// trusted) and this device.
    private func sendSyncCopy(_ content: Relay_Content_Content, syncRecipient: String, timestamp: Int64) async {
        var sync = content
        sync.syncRecipient = syncRecipient
        guard let sessions,
              let data = try? sync.serializedData(),
              let padded = try? ContentPadding.pad(data) else { return }

        // Fetched fresh every few minutes to catch newly linked devices (a
        // sealed send can't tell us about them), not before every copy.
        let devices: [OutboxDevice]
        do {
            if ownDevicesRefreshedAt.map({ Date().timeIntervalSince($0) > Self.ownDevicesRefreshInterval }) ?? true {
                try await sessions.refreshDevices(of: ownAccount)
                ownDevicesRefreshedAt = Date()
            }
            // An empty list (no other devices) isn't an error.
            devices = sessions.knownDevices(of: ownAccount)
                .filter { $0.id != ownDeviceId && !($0.mailboxId ?? "").isEmpty }
        } catch {
            log.warning("self-sync: resolve own devices failed: \(Self.describe(error), privacy: .public)")
            return
        }
        guard !devices.isEmpty else {
            log.debug("self-sync: no other own devices to sync to")
            return
        }
        let policy = DeliveryPolicy.ownDeviceSync
        do {
            // Sealed too: an authenticated self-send alongside a sealed send
            // would reveal the sender.
            if await recipientSupportsSealed(ownAccount) {
                try await sendSealed(padded, to: ownAccount, policy: policy)
                log.debug("self-sync: sealed to \(devices.count) own device(s)")
                return
            }
            let payloads = try devices.map { device in
                (mailboxId: device.mailboxId ?? "",
                 payload: DeviceMessagePayload(
                    deviceId: device.id, registrationId: device.registrationId,
                    message: try sessions.encrypt(padded, for: DeviceAddress(account: ownAccount, deviceId: device.id))))
            }
            for entry in payloads {
                let outcome = try await transport.sendSigned(
                    mailboxId: entry.mailboxId, payload: entry.payload, clientTimestamp: timestamp, policy: policy)
                switch outcome {
                case .ok, .mismatchedDevices:
                    continue
                default:
                    log.debug("self-sync: signed send outcome \(String(describing: outcome), privacy: .public)")
                    return
                }
            }
            log.debug("self-sync: sent to \(devices.count) own device(s)")
        } catch {
            log.warning("self-sync: send failed: \(Self.describe(error), privacy: .public)")
        }
    }

    /// Returns once every sync copy queued so far has gone (or failed).
    public func waitForSyncCopies() async {
        await syncSendTail?.value
    }

    // MARK: - Undo send

    /// Holds a new message for `seconds` before it leaves the phone. False if
    /// it was taken back meanwhile.
    public func holdForUndo(messageId: String, conversationId: String, seconds: Double) async -> Bool {
        undoableSend = UndoableSend(messageId: messageId, conversationId: conversationId,
                                    deadline: Date().addingTimeInterval(seconds))
        try? await Task.sleep(for: .seconds(seconds))
        if undoableSend?.messageId == messageId { undoableSend = nil }
        return undoneSends.remove(messageId) == nil
    }

    /// Takes the message back if it's still inside its window.
    public func takeBack(_ messageId: String) -> UndoableSend? {
        guard let pending = undoableSend, pending.messageId == messageId, pending.deadline > Date() else { return nil }
        undoableSend = nil
        undoneSends.insert(messageId)
        return pending
    }

    // MARK: - Resend

    /// Messages started and not finished, oldest first.
    public var pendingMessageIds: [String] { queue.autoResendIds }

    /// Resends failed messages that were cut off rather than refused, up to a
    /// few times each per run and only for a day.
    public func resendPending() async {
        guard !isResending, let source else { return }
        isResending = true
        defer { isResending = false }
        let cutoff = Int64(Date().addingTimeInterval(-Self.autoResendWindow).timeIntervalSince1970 * 1000)
        for id in queue.autoResendIds {
            guard let state = source.outgoingMessageState(id) else {
                queue.finish(id)
                continue
            }
            guard state.status == .failed else {
                if state.status != .sending { queue.stopAutoResend(id) }
                continue
            }
            let attempts = autoResendAttempts[id, default: 0]
            guard state.timestamp > cutoff, attempts < Self.maxAutoResendAttempts else {
                queue.stopAutoResend(id)
                continue
            }
            autoResendAttempts[id] = attempts + 1
            if !(await source.resendMessage(id)) { queue.finish(id) }
        }
    }

    /// Worth trying again by itself: the network or relay, not the message.
    public func isTransient(_ error: Error) -> Bool {
        if error is OutboxError { return false }
        if source?.isPermanentSendFailure(error) == true { return false }
        if case RelayAPIError.http(let status, _) = error { return status == 408 || status >= 500 }
        return true
    }

    private func scheduleResend() {
        guard let delay = transientResendDelay else { return }
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.resendPending()
        }
    }

    // MARK: - Scheduled messages

    public var scheduledMessages: [ScheduledSend] { queue.scheduled }

    public func schedule(_ body: String, in conversationId: String, at date: Date) {
        queue.schedule(ScheduledSend(id: UUID().uuidString, conversationId: conversationId,
                                     body: body, scheduledAt: date.timeIntervalSince1970))
    }

    public func cancelScheduled(id: String) {
        queue.cancelScheduled(id)
    }

    /// Sends the scheduled messages whose time has come.
    public func flushDueScheduled() async {
        let now = Date().timeIntervalSince1970
        for message in queue.scheduled where message.scheduledAt <= now {
            queue.cancelScheduled(message.id)
            await source?.sendScheduledMessage(message)
        }
    }

    // MARK: - Helpers

    private func requireSessions() throws -> any OutboxSessions {
        guard let sessions else { throw CancellationError() }
        return sessions
    }

    private func loadStringArray(_ key: String) -> [String] {
        (try? storage.data(forKey: key)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    private func saveStringArray(_ key: String, _ value: [String]) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        storage.setData(data, forKey: key)
    }

    /// The error's type only: descriptions can carry account ids.
    private static func describe(_ error: Error) -> String {
        String(describing: type(of: error))
    }
}
