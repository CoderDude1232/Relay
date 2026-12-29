//
//  MessagingService.swift
//  Relay
//
//  Ties CryptoCore, SecureStorage and RelayKit together: the connection loop,
//  the incoming-envelope pipeline, receipts, and per-device fan-out.
//

import AppIntents
import CryptoCore
import CryptoKit
import Foundation
import Intents
import LibSignalClient
import Network
import Observation
import UniformTypeIdentifiers
import RelayCore
import RelayKit
import SwiftProtobuf
import SecureStorage
import SwiftUI
import UIKit
import WidgetKit
import UserNotifications

/// A labelled profile link, sent end-to-end encrypted in ProfileUpdate. `id`
/// is not encoded. `nonisolated` keeps Codable synthesis off the MainActor.
nonisolated struct ProfileLink: Codable, Hashable, Identifiable {
    var id = UUID()
    var label: String = ""
    var url: String = ""
    enum CodingKeys: String, CodingKey { case label, url }
}

enum MessagingError: LocalizedError {
    case attachmentTooLarge
    case recipientCannotReceivePrivately

    var errorDescription: String? {
        switch self {
        case .attachmentTooLarge:
            return Supporter.shared.hasAccountPerks
                ? "Attachments can be up to 95 MB."
                : "Attachments can be up to 25 MB. Relay Supporters can send up to 95 MB."
        case .recipientCannotReceivePrivately:
            return "This contact's app can't receive sealed messages, so it wasn't sent. Ask them to update Relay."
        }
    }
}

enum GroupError: LocalizedError {
    case notFound
    case notAdmin

    var errorDescription: String? {
        switch self {
        case .notFound: return "That group no longer exists on this device."
        case .notAdmin: return "Only group admins can make this change."
        }
    }
}

/// Decrypted group-invite blob: what a joiner needs to bootstrap the group and
/// prove they held the link.
private struct GroupInvitePayload: Codable {
    let groupId: String
    let name: String
    let members: [String]
    let distributionId: String
    let inviteKey: Data
    /// Optional for links made by older builds.
    let admins: [String]?
    /// The group's revision when the link was made (optional for older links).
    /// A joiner starting from 1 would have its later changes dropped as stale.
    var revision: Int64? = nil
}

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    init?(base64URLEncoded s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }
}

@Observable
final class MessagingService {
    enum ConnectionState: Equatable {
        case disconnected, connecting, connected
    }

    private static func isEphemeralCallSignal(_ type: Relay_Content_CallMessage.TypeEnum) -> Bool {
        switch type {
        case .answer, .ice, .busy, .ringing, .groupJoin, .groupLeave, .linkRoster:
            return true
        // A join request must wake the host; admit/deny must reach a joiner
        // whose app was briefly backgrounded.
        case .offer, .hangup, .groupRing, .linkJoinRequest, .linkAdmit, .linkDeny, .UNRECOGNIZED:
            return false
        }
    }

    /// Only a hang-up (missed call) and a call-link join request put up a
    /// banner. An offer or group ring rings through VoIP push instead, and a
    /// normal push for it would show an empty "New message".
    private static func callSignalWakes(_ type: Relay_Content_CallMessage.TypeEnum) -> Bool {
        switch type {
        case .hangup, .linkJoinRequest, .UNRECOGNIZED: true
        default: false
        }
    }

    let credentials: RelayCredentials
    let serverURL: URL
    /// Our own username; nil for accounts saved before it was recorded.
    var username: String?
    /// Shared, certificate-pinned session for REST and the WebSocket.
    private let session: URLSession

    private(set) var conversations: [Conversation] = []
    /// False until the chat list has been read from storage once, so the list
    /// doesn't flash "No Conversations" while it loads.
    private(set) var hasLoadedConversations = false
    /// Encrypted chat-list sync (AccountStorage.swift).
    @ObservationIgnored var accountStorageUploadTask: Task<Void, Never>?
    @ObservationIgnored var lastChatListFingerprint: String?
    @ObservationIgnored private var siriPreviewTask: Task<Void, Never>?
    @ObservationIgnored private var regionAuthorizationObserver: NSObjectProtocol?

    /// Refreshes the Siri UI snapshot a moment after the chat list settles.
    func scheduleSiriPreviewWrite() {
        siriPreviewTask?.cancel()
        siriPreviewTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self, !self.isShutDown else { return }
            SiriPreviewCache.write(service: self)
            WatchBridge.shared.push(service: self)
        }
    }
    private(set) var callHistory: [StoredCall] = []
    private(set) var activeMessages: [StoredMessage] = []
    /// Ids of the latest messages that arrived while Relay was open (see
    /// `applyProcessed`'s `live`). The open chat sounds and taps only for these.
    @ObservationIgnored private var liveMessageIds: [String] = []
    /// How many of the newest messages the open chat loads; grows with
    /// "Load Earlier Messages".
    private(set) var activeMessageLimit = MessagingService.messagePageSize
    /// Whether the open chat has messages older than the ones loaded.
    private(set) var hasEarlierMessages = false
    static let messagePageSize = 100
    /// Bumped on every reload of the open chat, including ones that change
    /// no message (a poll vote, a reaction), for views that read other tables.
    private(set) var activeMessagesRevision = 0
    /// True while the message history backup is being restored after sign-in.
    var isRestoringHistory = false
    /// The account has a backup this device can't open yet (no matching
    /// iCloud Keychain key): it needs a passkey, the recovery key or the PIN.
    var backupNeedsUnlock = false
    /// Message history backup in progress (0...1), or nil when idle.
    var historyBackupProgress: Double?
    /// Why the last backup attempt failed, until one succeeds.
    var historyBackupError: String?
    /// Bumped when a backup finishes, so Settings re-reads its date and size.
    var historyBackupRevision = 0
    /// Backup was turned off but the relay hasn't confirmed deleting it yet;
    /// retried on reconnect until it does.
    var historyDeletionPending = false
    /// Bumped whenever a scam check stores a result, so request banners and
    /// list labels refresh (see ScamCheck.swift).
    var scamFlagsRevision = 0
    private(set) var activeConversationId: String?
    /// Set to the conversation ID whose messages have just finished loading.
    /// Lets ChatView distinguish "still loading" from "genuinely empty".
    private(set) var messagesLoadedConversationId: String? = nil
    private(set) var connectionState: ConnectionState = .disconnected
    /// The phone is online but the relay hasn't answered for a while at any of
    /// its addresses: likely a network that blocks Relay. The chat list shows a
    /// warning instead of an endless spinner.
    private(set) var relayUnreachable = false
    @ObservationIgnored private var connectingSince: Date?
    @ObservationIgnored var hasNetwork = true
    private(set) var authenticationExpired = false
    /// Per-conversation so the chat list can show typing for chats that aren't open.
    private(set) var typingConversations: Set<String> = []
    /// Key transparency results by account (MessagingService+KeyTransparency).
    var keyTransparencyStatus: [String: TransparencyStatus] = [:]
    @ObservationIgnored var keyTransparencyCheckedAt: [String: Date] = [:]
    /// Mute expiry per conversation: Int64.max = forever, positive = Unix ms expiry.
    private var muteExpiries: [String: Int64] = [:]
    var onCallMessage: ((CallInfo) async -> Void)?
    /// Called for a verified nuke command; must wipe local storage.
    var onNukeReceived: (() async -> Void)?
    /// The relay removed this device (replaced by a new sign-in, or unlinked);
    /// its credentials are dead, so sign out locally.
    var onRemovedFromAccount: (() async -> Void)?
    /// Set while this device is removing itself, so the relay's echo isn't
    /// mistaken for an external removal.
    var isRemovingSelf = false

    let storage: SecureStore
    private let keychain: KeychainSecureStore
    let engine: CryptoEngine
    let processor: EnvelopeProcessor
    let api: RelayAPIClient
    /// Anonymous send tokens for sealed sends, rings and sealed fetches.
    private let sendTokens: SendTokenPool
    private let maintainer = PreKeyMaintainer()
    let attachmentStore = AttachmentBlobStore(appGroupId: AppModel.appGroupId)
    private let allocator: KVPreKeyIdAllocator
    var socket: RelayWebSocket?
    private var connectionTask: Task<Void, Never>?
    /// HTTP/3 queue polling for when the WebSocket can't connect (congested
    /// networks). The WebSocket stays the primary path.
    private var pollTask: Task<Void, Never>?
    /// Whether the WebSocket is up and draining; gates the poll fallback. Not the
    /// same as `connectionState`, which goes `.connected` once the server is
    /// reachable over QUIC, even without the TCP socket.
    var socketLive = false
    private var expireTask: Task<Void, Never>?
    private var typingResetTasks: [String: Task<Void, Never>] = [:]
    let log = RelayLog("messaging")
    /// Every safety-number decision, with the reason, for the debug log.
    let safetyLog = RelayLog("safety")

    // Caches to keep DB queries out of SwiftUI render passes.
    private var nameCache: [String: String] = [:]
    private var avatarCache: [String: Data?] = [:]
    private var cachedActiveGroup: StoredGroup?? = nil  // nil = uncached; .some(nil) = confirmed 1:1
    // Coalesces rapid refresh calls into one deferred update.
    private var conversationsRefreshScheduled = false
    private var conversationsRefreshVersion: Int = 0
    // Suppresses per-envelope refreshes while draining the queue on connect.
    // Starts false so the init-time refreshConversations() populates App Group storage.
    private var isDrainingQueue = false
    /// Persisted in the encrypted kv table.
    private(set) var blockedAccounts: Set<String> = []
    /// Conversation that tried to send to a replacement identity key before
    /// the user acknowledged the new safety number.
    private(set) var blockedSafetyWarningConversationId: String?
    private var pathMonitor: NWPathMonitor?
    private(set) var isOnWifi: Bool = true
    /// Bluetooth messaging (Nearby/, docs/NEARBY.md).
    @ObservationIgnored private(set) lazy var nearby = NearbyService(service: self)
    @ObservationIgnored private var keysSettledAt: [String: Date] = [:]
    @ObservationIgnored var lastPeopleSummary = ""
    /// Queue entries being sent right now, and people whose queue is being
    /// worked through (Nearby/MessagingService+Delivery.swift).
    @ObservationIgnored var deliveriesInFlight: Set<String> = []
    @ObservationIgnored var peersBeingSent: Set<String> = []
    @ObservationIgnored var peersToSendAgain: Set<String> = []
    /// iOS Low Data Mode is on for the current network.
    private(set) var isLowDataMode = false

    // MARK: Sealed sender
    /// This device's cached sealed-sender delivery certificate and its expiry
    /// (ms). Refreshed a day before it lapses.
    var cachedSenderCert: SavedCertificate?
    /// Per-account sealed-sender access keys, captured when we fetch prekey
    /// bundles. Needed to address a recipient on the unauthenticated path.
    private var peerAccessKeys: [String: Data] = [:]

    init(credentials: RelayCredentials, serverURL: URL, username: String?, storage: SecureStore, keychain: KeychainSecureStore, session: URLSession) throws {
        self.credentials = credentials
        self.serverURL = serverURL
        self.username = username
        self.storage = storage
        self.keychain = keychain
        self.session = session
        self.engine = try storage.makeCryptoEngine(
            accountId: credentials.accountId,
            deviceId: credentials.deviceId
        )
        self.processor = EnvelopeProcessor(
            storage: storage,
            engine: engine,
            ownAccountId: credentials.accountId,
            sealedSenderTrustRoot: RelayConfig.sealedSenderTrustRoot,
            processLock: .envelopeProcessing(appGroupId: AppModel.appGroupId)
        )
        let sendTokens = SendTokenPool()
        self.sendTokens = sendTokens
        self.api = RelayAPIClient(baseURL: serverURL, credentials: credentials, session: session,
                                  signer: DeviceAuthSigner(keychain: keychain),
                                  stepUp: { await StepUpCoordinator.shared.confirm() },
                                  sendToken: { await sendTokens.take() })
        Task { [api] in await sendTokens.configure(api) }
        self.allocator = KVPreKeyIdAllocator(database: storage.database)
        StepUpCoordinator.shared.api = api
        // The debug log lives in this service's database, so it goes with it.
        DebugLog.shared.attach(storage.debugLog)
        loadMuteExpiries()
        loadBlockedAccounts()
        refreshConversations()
        refreshCallHistory()
    }

    // MARK: - Lifecycle

    /// A 1:1 OFFER or a GROUP_RING the NSE decrypted, kept for the app to
    /// replay after the VoIP push wakes it.
    private struct PendingCallOffer: Codable {
        let callId: String
        let callerAccount: String
        let sdp: String
        var isGroupRing: Bool? = nil
        var groupId: String? = nil
        var ice: String? = nil
        var participants: [String]? = nil
    }

    private static let pendingCallOfferPrefix = "pending-call-offer:"

    /// Every call signal the NSE decrypted (OFFER, ICE, GROUP_RING, mesh
    /// messages...), kept in arrival order for the app to replay. Without the
    /// ICE candidates a call answered from the lock screen can't connect.
    private struct PendingCallMessage: Codable {
        let callId: String
        let type: CallInfo.CallType
        let sdp: String
        let ice: String
        let callerAccount: String
        let groupId: String
        let targetAccount: String
        let participants: [String]
        let receivedAt: Int64
    }

    private static let pendingCallMessagePrefix = "pending-call-msg:"

    /// For PushKitDelegate's VoIP token registration.
    var apiClient: RelayAPIClient { api }

    /// This account's identity key, serialized (for the key directory checks).
    func ownIdentityKey() -> Data? { try? engine.identityKey() }

    /// Redeems a one-time contact invite and returns the inviter's username.
    /// Throws if the token is spent or expired.
    func claimContactInvite(token: String) async throws -> String {
        let (_, username) = try await api.claimContactInvite(token: token)
        return username
    }

    /// Mints a one-time contact invite link.
    func createContactInviteLink() async throws -> URL {
        let (token, _) = try await api.createContactInvite()
        guard let url = URL(string: "https://relaymsg.app/c/\(token)") else {
            throw RelayAPIError.malformedResponse
        }
        return url
    }

    /// Messaging works without push; AppModel tries again on reconnect.
    @discardableResult
    func uploadPushToken(_ token: String) async -> Bool {
        do {
            try await api.setAPNSToken(token)
            return true
        } catch {
            log.warning("apns token upload failed: \(error)")
            return false
        }
    }

    /// Called each time the relay is reachable again (AppModel re-sends
    /// whatever didn't make it up at launch).
    var onConnected: (() -> Void)?

    func publishInitialKeys() async throws {
        try await maintainer.publishInitialKeys(api: api, engine: engine, allocator: allocator)
    }

    /// Once per launch we re-publish a fresh signed prekey so the relay's bundle
    /// matches the local key store (a reinstall can wipe local keys while the
    /// server keeps the old ones).
    private var didRepublishKeysThisLaunch = false

    /// OFFER and HANGUP must survive offline delivery; ANSWER/ICE/BUSY/RINGING
    /// are live control traffic and must not trigger normal APNs alerts.
    @discardableResult
    func sendCallMessage(_ msg: Relay_Content_CallMessage, to account: String) async -> Bool {
        var content = Relay_Content_Content()
        content.call = msg
        do {
            try await waitForSocketIfNeeded()
            try await sendContent(
                try content.serializedData(),
                toPeer: account,
                clientTimestamp: Int64(Date().timeIntervalSince1970 * 1000),
                ephemeral: Self.isEphemeralCallSignal(msg.type),
                wake: Self.callSignalWakes(msg.type)
            )
            log.info("call signal sent type=\(String(describing: msg.type))")
            return true
        } catch {
            log.warning("call message send failed type=\(String(describing: msg.type)): \(error)")
            return false
        }
    }

    func sendGroupCallMessage(_ msg: Relay_Content_CallMessage, toAccounts accounts: [String]) async {
        await withTaskGroup(of: Void.self) { group in
            for account in accounts {
                group.addTask { _ = await self.sendCallMessage(msg, to: account) }
            }
        }
    }

    func triggerGroupCallPushes(accounts: [String], callId: String, callerName: String, kind: CallKind) async {
        for account in accounts {
            await triggerCallPush(account: account, callId: callId)
        }
    }

    /// The ring is anonymous: it goes to each device's mailbox with the callee's
    /// access key, like a sealed send, and carries only the call id. The caller's
    /// identity travels in the encrypted OFFER.
    func triggerCallPush(account: String, callId: String) async {
        do {
            if knownAccessKey(account) == nil { try await refreshSessions(withPeer: account) }
            guard let accessKey = knownAccessKey(account) else { return }
            for device in try await knownMailboxDevices(ofPeer: account) {
                guard let mailbox = device.mailboxId, !mailbox.isEmpty else { continue }
                do {
                    try await api.ringCall(destinationMailbox: mailbox, accessKey: accessKey, callId: callId)
                } catch {
                    log.warning("call ring failed: \(error)")
                }
            }
        } catch {
            log.warning("call ring setup failed: \(error)")
        }
    }

    private func waitForSocketIfNeeded() async throws {
        var attempts = 0
        while socket == nil && attempts < 20 {
            try await Task.sleep(for: .milliseconds(250))
            attempts += 1
        }
        if socket == nil { throw RelayWebSocketError.notConnected }
    }

    /// Replays call offers the NSE decrypted while the app was locked (it has to
    /// decrypt them to suppress the generic banner), so answering from CallKit
    /// can still send an ANSWER.
    func replayPendingCallOffers() async {
        let rows = (try? storage.database.query(
            "SELECT key, value FROM kv WHERE key LIKE ?",
            [.text(Self.pendingCallOfferPrefix + "%")]
        )) ?? []

        for row in rows {
            guard let key = row.first?.string,
                  let data = row.dropFirst().first?.data,
                  let offer = try? JSONDecoder().decode(PendingCallOffer.self, from: data)
            else { continue }

            let isGroupRing = offer.isGroupRing == true
            await onCallMessage?(CallInfo(
                callId: offer.callId,
                type: isGroupRing ? .groupRing : .offer,
                sdp: offer.sdp,
                ice: offer.ice ?? "",
                callerAccount: offer.callerAccount,
                groupId: offer.groupId ?? "",
                participants: offer.participants ?? []
            ))
            try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text(key)])
        }

        // Then every other signal, in the order the NSE received it.
        let messages = (try? storage.database.query(
            "SELECT key, value FROM kv WHERE key LIKE ? ORDER BY key",
            [.text(Self.pendingCallMessagePrefix + "%")]
        )) ?? []
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for row in messages {
            guard let key = row.first?.string else { continue }
            try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text(key)])
            guard let data = row.dropFirst().first?.data,
                  let m = try? JSONDecoder().decode(PendingCallMessage.self, from: data),
                  now - m.receivedAt < 120_000   // a call signal older than this is moot
            else { continue }
            await onCallMessage?(CallInfo(
                callId: m.callId, type: m.type, sdp: m.sdp, ice: m.ice, callerAccount: m.callerAccount,
                groupId: m.groupId, targetAccount: m.targetAccount, participants: m.participants
            ))
        }
    }

    private var didSweepInterruptedSends = false
    /// Automatic resends this run, by message id (see resendPendingSends).
    private var autoResendAttempts: [String: Int] = [:]
    private var isResendingPendingSends = false

    // MARK: Demo accounts (App Review)

    static let demoAccountKey = "relay.isDemoAccount"

    /// Server-flagged demo account: it can only reach other demo accounts and
    /// its login can't change.
    var isDemoAccount: Bool = UserDefaults.standard.bool(forKey: MessagingService.demoAccountKey)
    /// Child safety and terrorism reports this account filed that the Relay
    /// team hasn't closed: reported username (or account id) → filed at, ms.
    /// While any is open, the Relay Team chat takes no photos or files.
    var openSensitiveReports: [String: Int64] = MessagingService.loadOpenSensitiveReports()

    /// For a demo account, also adds the other demo accounts to the chat list.
    func refreshDemoStatus() async {
        guard let status = try? await apiClient.demoStatus() else { return }
        isDemoAccount = status.demo
        UserDefaults.standard.set(status.demo, forKey: Self.demoAccountKey)
        guard status.demo else { return }
        for peer in status.peers where !conversations.contains(where: { !$0.isGroup && $0.peerUsername == peer }) {
            _ = try? await startConversation(username: peer)
        }
    }

    /// Set at sign-out. Callbacks that still hold this service (a VoIP wake,
    /// a debounced preview write) must not bring the old account back.
    private(set) var isShutDown = false

    /// Stops for good: the account is being signed out or wiped.
    /// What to do about a device the user doesn't recognise. Unlinking alone
    /// isn't enough: a linked device holds the account's security key.
    static let untrustedDeviceAdvice = "If this wasn't you, unlink it in Profile → Linked Devices, then sign in to your account again on this iPhone so the account gets a new security key, and check your passkeys, recovery key and account password."

    func shutDown() {
        isShutDown = true
        // Before the database key is forgotten or the file deleted.
        DebugLog.shared.detach()
        LocationShareManager.shared.stopAll()
        siriPreviewTask?.cancel()
        siriPreviewTask = nil
        stop()
    }

    /// Older builds put the "imported from WhatsApp" line after the imported
    /// history, at the time of the import, so the chat list showed it instead
    /// of the last message. Moves those lines above the history, once.
    private func moveWhatsAppImportNoticesOnce() {
        let key = "relay.whatsAppNoticesMoved"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try storage.database.run(
                """
                UPDATE messages SET timestamp = (
                    SELECT MIN(i.timestamp) - 1 FROM messages i
                     WHERE i.conversation_id = messages.conversation_id AND i.id LIKE ?)
                 WHERE sender_account = ? AND body LIKE ?
                   AND EXISTS (SELECT 1 FROM messages i
                                WHERE i.conversation_id = messages.conversation_id AND i.id LIKE ?)
                """,
                [.text(Self.importedIdPrefix + "%"), .text(Self.systemSender),
                 .text("% imported from WhatsApp. They're only on this device."),
                 .text(Self.importedIdPrefix + "%")]
            )
            UserDefaults.standard.set(true, forKey: key)
            refreshConversations()
        } catch {
            // Tried again next launch.
        }
    }

    func start() {
        guard connectionTask == nil, !isShutDown else { return }
        isStopped = false
        Task { await refreshDemoStatus() }
        if !didSweepInterruptedSends {
            // Only on the first start of this process: nothing can be mid-send
            // yet, so anything still "sending" was interrupted by a kill.
            didSweepInterruptedSends = true
            failInterruptedSends()
            // Older builds donated every chat; suggestions are now opt-in.
            if !PrivacyPreferences.shareSuggestionsEnabled { INInteraction.deleteAll(completion: nil) }
            moveWhatsAppImportNoticesOnce()
        }
        loadDirectoryDecoySeed()
        // Connecting from the first frame, not "offline" until the loop runs.
        if connectionState == .disconnected { connectionState = .connecting }
        connectionTask = Task { await runConnectionLoop() }
        pollTask = Task { [weak self] in await self?.runQueuePollLoop() }
        Task { [weak self] in
            await self?.publishDeviceLabel(force: false)
            // Labels the notification extension stored while the app was closed.
            await self?.handleOwnDeviceLabels()
        }
        if regionAuthorizationObserver == nil {
        regionAuthorizationObserver = NotificationCenter.default.addObserver(
            forName: .deviceRegionAuthorizationChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.publishDeviceLabel(force: true) }
        }
        }
        // The relay's per-device default is off; tell it this device's choice.
        Task { [weak self] in
            guard let self else { return }
            try? await self.api.setPushIncludeContent(self.pushIncludeContent)
        }
        // Backup addresses, kept for the day this network blocks the main one.
        if RelayFallback.isListStale {
            Task { [weak self] in try? await self?.api.refreshFallbackHosts() }
        }
        startPathMonitor()
        // Only while Relay is on screen; a push can start it in the background.
        if UIApplication.shared.applicationState != .background { nearby.start() }
        // Housekeeping once per start: dedup claims, orphaned files, and
        // App Group files written before they were sealed.
        try? storage.messages.pruneProcessedEnvelopes()
        sweepAttachmentFiles()
        ShareBridge.sealLegacyFiles()
        expireTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await MainActor.run {
                    guard let self else { return }
                    // Notifications of expired messages go too.
                    let now = Int64(Date().timeIntervalSince1970 * 1000)
                    let expired = (try? self.storage.database.query(
                        "SELECT conversation_id, id FROM messages WHERE expires_at IS NOT NULL AND expires_at <= ?",
                        [.integer(now)]
                    )) ?? []
                    let affected = Set(expired.compactMap { $0.first?.string })
                    _ = try? self.storage.messages.deleteExpiredMessages(now: now)
                    self.removeDeliveredNotifications(
                        forConversations: affected, messageIds: Set(expired.compactMap { $0.count > 1 ? $0[1].string : nil }))
                    if !affected.isEmpty { self.sweepAttachmentFiles() }
                    self.refreshConversations()
                    // The open chat shows its own copy of the messages; drop the
                    // expired ones from the screen too.
                    if let active = self.activeConversationId, affected.contains(active) {
                        self.refreshActiveMessages(ifShowing: active)
                    }
                }
                await self?.flushDueScheduledMessages()
            }
        }
    }

    /// Removes delivered notifications in these chats (their threads), so a
    /// message that expired, was unsent or edited doesn't linger on the lock
    /// screen with its old text. With `messageIds`, a notification that names
    /// its message goes only if it's one of them; ones that don't say go too.
    func removeDeliveredNotifications(forConversations ids: Set<String>, messageIds: Set<String>? = nil) {
        guard !ids.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            let stale = delivered.filter {
                guard ids.contains($0.request.content.threadIdentifier) else { return false }
                guard let messageIds, let shown = $0.request.content.userInfo["relayMessageId"] as? String else { return true }
                return messageIds.contains(shown)
            }
            .map(\.request.identifier)
            if !stale.isEmpty { center.removeDeliveredNotifications(withIdentifiers: stale) }
        }
    }

    private func startPathMonitor() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let online = path.status == .satisfied
            let constrained = path.isConstrained
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Back online: reconnect now, not when the back-off ends.
                if online, !self.hasNetwork || self.isOnWifi != wifi, !self.socketLive {
                    self.backoffSleep?.cancel()
                }
                self.isOnWifi = wifi
                self.isLowDataMode = constrained
                self.hasNetwork = online
                self.nearby.pathChanged(online: online)
                // A different network may not block the relay: start over.
                self.connectingSince = nil
                if !online { self.relayUnreachable = false }
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        pathMonitor = monitor
    }

    /// Set by stop(), cleared by start(): envelopes already chained when the
    /// app stops are left for the relay to deliver again.
    var isStopped = false

    func stop() {
        isStopped = true
        nearby.stop()
        connectionTask?.cancel()
        connectionTask = nil
        pollTask?.cancel()
        pollTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        expireTask?.cancel()
        expireTask = nil
        profileRefreshTask?.cancel()
        profileRefreshTask = nil
        // Lets a background refresh know it must start() the service again.
        connectionState = .disconnected
        socketLive = false
        isDrainingQueue = false
        let socket = socket
        self.socket = nil
        guard let socket else { return }
        // Stay alive long enough to send the WebSocket close; otherwise the
        // relay may consider us online until its ~60s pong timeout and not push.
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "relay-ws-close")
        Task {
            await socket.disconnect()
            await MainActor.run {
                if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
            }
        }
    }

    /// How long connecting may fail, with a working network, before the app
    /// says it can't reach Relay.
    private static let unreachableAfter: TimeInterval = 20

    private func noteConnectAttemptFailed() {
        guard hasNetwork else { return }
        let since = connectingSince ?? Date()
        connectingSince = since
        if Date().timeIntervalSince(since) >= Self.unreachableAfter, !relayUnreachable {
            relayUnreachable = true
        }
    }

    private func noteConnected() {
        connectingSince = nil
        if relayUnreachable { relayUnreachable = false }
        Task { await syncProfilesAfterConnecting() }
        Task { await resendPendingSends() }
        Task { await resendWaitingSends() }
        sendEverythingQueued()
        Task { await settleChangedKeys() }
        startWaitingChecks()
        onConnected?()
    }

    /// Try Again: reconnect straight away rather than after the back-off.
    func retryConnection() {
        connectingSince = nil
        relayUnreachable = false
        connectionTask?.cancel()
        connectionTask = nil
        pollTask?.cancel()
        pollTask = nil
        if let socket {
            self.socket = nil
            socketLive = false
            Task { await socket.disconnect() }
        }
        start()
    }

    /// The reconnect back-off's sleep; cut short when the network comes back.
    var backoffSleep: Task<Void, Never>?

    private func runConnectionLoop() async {
        var backoffSeconds = 1.0
        while !Task.isCancelled {
            if connectionState != .connected { connectionState = .connecting }
            socketLive = false
            do {
                // QUIC preflight. This races HTTP/3, so it can succeed on congested
                // networks where the TCP WebSocket can't; the app is then usable
                // (send over HTTP/3, receive via the poll loop), so mark connected.
                _ = try await api.listDevices()
                authenticationExpired = false
                connectionState = .connected
                noteConnected()
                isDrainingQueue = false
                // Warm the sealed-sender certificate (cached ~7 days).
                Task { _ = try? await self.senderCertificate() }
            } catch RelayAPIError.http(let status, _) where status == 401 {
                log.warning("relay credentials expired; stopping reconnect loop")
                authenticationExpired = true
                isDrainingQueue = false
                connectionState = .disconnected
                connectionTask = nil
                return
            } catch {
                log.warning("relay auth/connectivity preflight failed: \(error.localizedDescription)")
                connectionState = .connecting
                noteConnectAttemptFailed()
            }
            // Apply NSE-stored control messages before newer queued envelopes.
            await drainPendingControlMessages(sendReceipts: false)
            let socket = RelayWebSocket(baseURL: serverURL, credentials: credentials, session: session,
                                        signer: DeviceAuthSigner(keychain: keychain))
            self.socket = socket
            for await event in await socket.connect() {
                switch event {
                case .queueDrained:
                    socketLive = true
                    isDrainingQueue = false
                    connectionState = .connected
                    noteConnected()
                    Task {
                        await self.monitorOwnKeysIfDue()
                        await self.checkWitnessIfDue()
                    }
                    backoffSeconds = 1.0
                    // Includes the open chat: envelopes the NSE already stored are
                    // skipped as duplicates and wouldn't refresh it themselves.
                    reloadActiveConversation()
                    // With the socket live, send the receipts the NSE deferred.
                    await drainPendingControlMessages()
                    Task {
                        await self.upgradeRecoveryKeyHashIfNeeded()
                        await self.noteAccountPasswordNeedsUpdateIfNeeded()
                        await self.ensureICloudBackupUnlock()
                        await self.restoreHistoryIfNeeded()
                        await self.syncHistoryBackupSetting()
                        await self.backUpHistoryIfDue()
                    }
                    if !didRepublishKeysThisLaunch {
                        didRepublishKeysThisLaunch = true
                        do {
                            try await maintainer.republishSignedPreKey(api: api, engine: engine, allocator: allocator)
                            try? storage.signalStore.pruneReplacedPreKeys()
                        } catch {
                            log.warning("signed prekey republish failed: \(error)")
                        }
                    }
                    do {
                        try await maintainer.replenishIfNeeded(api: api, engine: engine, allocator: allocator)
                    } catch {
                        log.warning("prekey replenishment failed: \(error)")
                    }
                    await publishEnvelopeKeyIfNeeded()
                    await ensureNoteToSelf()
                    ensureRelayAccount()
                case .envelope(let envelope):
                    await handleEnvelope(envelope)
                case .nukeCommand(let nuke):
                    await handleNukeEvent(nuke)
                case .deviceListChanged(let change):
                    if change.action == .removed, change.deviceId == credentials.deviceId {
                        guard !isRemovingSelf else { break }
                        await onRemovedFromAccount?()
                        return
                    }
                    Task { try? await self.refreshDeviceList() }
                    // A new device of ours needs our label to show us by name.
                    if change.action == .added {
                        Task { await self.publishDeviceLabel(force: true) }
                        // Every other device says so, not just the one that
                        // linked it (where a notice is easy to delete).
                        postRelayNotice("A new device (device \(change.deviceId)) was added to your account. \(Self.untrustedDeviceAdvice)")
                    }
                case .accountNotice(let kind, let timeMs):
                    noteAccountChange(kind: kind, timeMs: timeMs)
                case .reportUpdate(let ref, let status, let reportedUsername, _):
                    noteReportUpdate(ref: ref, status: status, reportedUsername: reportedUsername)
                case .disconnected:
                    isDrainingQueue = false
                    break
                }
            }
            // A cancelled loop (Try Again) must not clear the newer connection.
            guard !Task.isCancelled else {
                await socket.disconnect()
                return
            }
            self.socket = nil
            socketLive = false
            isDrainingQueue = false
            // Don't force `.disconnected`: we may still be usable via QUIC and
            // the poll loop, and the next preflight re-checks reachability.
            guard !Task.isCancelled else { return }
            let delay = backoffSeconds
            let sleep = Task { _ = try? await Task.sleep(for: .seconds(delay)) }
            backoffSleep = sleep
            await sleep.value
            backoffSleep = nil
            backoffSeconds = min(backoffSeconds * 2, 30)
        }
    }

    // MARK: - Incoming pipeline

    /// Pulls queued envelopes over HTTP/3 while the WebSocket is down. Dedup by
    /// envelope id makes overlap with the socket harmless.
    private func runQueuePollLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            // Keyed on the socket, not connectionState (which may be "connected" via QUIC).
            guard !socketLive else { continue }
            guard let envelopes = try? await api.fetchQueue() else { continue }
            for envelope in envelopes {
                await handleEnvelope(envelope)
            }
        }
    }

    private var queueRefetchScheduled = false

    /// The relay sends its queue only when the socket connects, so an envelope
    /// left unacked after a storage failure is fetched again in a little while
    /// instead of waiting for the next connection.
    private func scheduleQueueRefetch() {
        guard !queueRefetchScheduled else { return }
        queueRefetchScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(30))
            queueRefetchScheduled = false
            guard !isStopped, let envelopes = try? await api.fetchQueue() else { return }
            for envelope in envelopes { await handleEnvelope(envelope) }
        }
    }

    /// Acks over the WebSocket when live, else over REST.
    private func ackEnvelope(_ id: String) async {
        if socketLive, let socket {
            try? await socket.ack(envelopeId: id)
        } else {
            try? await api.ackMessage(envelopeId: id)
        }
    }

    /// Tail of the envelope-processing chain. The WebSocket and poll loops can
    /// overlap; chaining keeps decrypts (and ratchet advances) strictly serial.
    var envelopeChain: Task<Void, Never>?

    /// Waits (up to `timeout`) for the envelope being processed, if any. The
    /// processor holds a file lock in the shared container while it works, and
    /// iOS kills a suspended app holding one (0xdead10cc), so the app waits for
    /// this before ending its background time.
    func waitForInFlightProcessing(timeout: Duration = .seconds(3)) async {
        guard let chain = envelopeChain else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await chain.value }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    private func handleEnvelope(_ envelope: IncomingEnvelope) async {
        let previous = envelopeChain
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?.processEnvelope(envelope)
        }
        envelopeChain = task
        await task.value
    }

    private func processEnvelope(_ envelope: IncomingEnvelope) async {
        // Stopped (going to the background): don't start on more envelopes,
        // which would take the shared-container lock just as the app is
        // suspended. No ack, so the relay delivers it again.
        guard !isStopped else { return }
        // Blocked senders are still decrypted to keep the ratchet in step, then
        // dropped by `process(_:blockedAccounts:)`.
        var attempt = 0
        while true {
            do {
                // Off the main thread; `handleEnvelope`'s chain keeps it serial.
                let proc = processor
                let blocked = blockedAccounts
                let result = try await Task.detached(priority: .userInitiated) {
                    try proc.process(envelope, blockedAccounts: blocked)
                }.value
                Task { await self.ackEnvelope(envelope.id) }
                await applyProcessed(result, outerSender: envelope.senderAccount,
                                     live: AppActivity.isLive(serverTimestamp: envelope.serverTimestamp))
            } catch where EnvelopeProcessor.isTransientStorageFailure(error) {
                // Rolled back, nothing lost: try again shortly, then leave it
                // queued for the next connection rather than dropping it.
                attempt += 1
                log.warning("envelope storage failed, attempt \(attempt): \(error)")
                guard attempt < 3, !isStopped else { scheduleQueueRefetch(); return }
                try? await Task.sleep(for: .seconds(attempt))
                continue
            } catch {
                // Acked anyway, or an undecryptable envelope would redeliver forever.
                Task { await self.ackEnvelope(envelope.id) }
                log.error("failed to process encrypted envelope: \(error)")
                handlePossiblePreKeyDesync(error)
            }
            return
        }
    }

    /// Group messages that arrived before their group (see
    /// `EnvelopeProcessor.replayDeferredGroupContent`), now that group updates
    /// have been applied.
    func replayDeferredGroupContent() async {
        let proc = processor
        let blocked = blockedAccounts
        let results = await Task.detached(priority: .userInitiated) {
            proc.replayDeferredGroupContent(blockedAccounts: blocked)
        }.value
        for result in results {
            await applyProcessed(result, outerSender: "")
        }
    }

    /// `live`: arrived while Relay was already open, rather than drained from
    /// the queue on opening. Only live messages get the in-app banner, sound
    /// and haptic; queued ones were already announced by their push.
    func applyProcessed(_ result: ProcessedEnvelope, outerSender: String, live: Bool = false) async {
        // A cached page could show an edited, unsent or expired message for a
        // moment; anything arriving for a chat drops its page.
        if let conversationId = result.conversationId, conversationId != activeConversationId {
            forgetMessagePage(conversationId)
        }
        if result.removesNotifications, let conversationId = result.conversationId {
            removeDeliveredNotifications(forConversations: [conversationId],
                                         messageIds: result.removedMessageId.map { [$0] })
        }
        do {
            if let timestamp = result.sideEffects.deliveryReceiptTimestamp {
                let groupId = result.conversationId.flatMap { group(for: $0)?.id }
                // Sealed envelopes have no outer sender; receipt the identity
                // authenticated by decryption.
                await sendReceipt(.delivery, timestamps: [timestamp], toPeer: result.peerAccount ?? outerSender, groupId: groupId)
            }
            // The processor may have just recorded the sender's certificate-
            // attested username; drop any memoized fallback name.
            if let peer = result.peerAccount { nameCache[peer] = nil }
            if let typingStarted = result.typingStarted {
                applyPeerTyping(started: typingStarted, peerAccount: result.peerAccount,
                                groupConversationId: result.conversationId)
            }
            if result.outcome == .stored, let conversationId = result.conversationId {
                clearPeerTyping(for: conversationId) // a real message ends typing
                if let note = result.notification, live {
                    if !note.messageId.isEmpty { noteLiveMessage(note.messageId) }
                    presentInAppBanner(conversationId: conversationId, senderAccount: note.senderAccount,
                                       text: Self.bannerText(note.body))
                }
                // @mentions still notify in muted conversations.
                if let body = result.notification?.body,
                   let me = username,
                   Mentions.contains(body, username: me),
                   isConversationMuted(conversationId),
                   activeConversationId != conversationId
                {
                    postMentionNotification(body: body, senderAccount: result.peerAccount ?? "", conversationId: conversationId)
                }
            }
            if let conversationId = result.conversationId {
                refreshConversations()
                refreshActiveMessages(ifShowing: conversationId)
                // Open conversation: mark read right away.
                if activeConversationId == conversationId {
                    Task { await markVisibleMessagesRead(in: conversationId) }
                }
                // Special-prefix messages (notepad, location). Use this envelope's
                // body; `activeMessages` refreshes asynchronously and is stale here.
                if result.outcome == .stored, let body = result.notification?.body {
                    if body.hasPrefix(notepadPrefix) {
                        let content = String(body.dropFirst(notepadPrefix.count))
                        setNotepadContent(content, for: conversationId)
                    } else if let payload = LocationPayload.decode(body) {
                        LocationShareManager.shared.handleIncoming(
                            payload: payload, fromConversation: conversationId)
                    }
                }
            }
            if result.pollVoteInfo != nil, let conversationId = result.conversationId {
                refreshActiveMessages(ifShowing: conversationId)
            }
            if let groupUpdate = result.groupUpdate {
                await handleGroupUpdate(groupUpdate, authenticatedSender: result.peerAccount)
                await replayDeferredGroupContent()
            }
            if let profile = result.profile {
                // Off the envelope chain: an avatar download (up to 26 MB) must
                // not hold up the call signals queued behind it.
                Task { await self.applyPeerProfile(profile) }
            }
            if let callInfo = result.callInfo {
                await onCallMessage?(callInfo)
            }
            if let shot = result.screenshotAlert {
                let name = displayName(forAccount: shot.senderAccount)
                insertSystemLine("\(name) took a screenshot", conversationId: shot.conversationId)
            }
            if let upd = result.screenSecurityUpdate {
                try? storage.messages.setConversationPeerScreenSecurity(upd.conversationId, enabled: upd.enabled)
                refreshConversations()
            }
            if result.updatedOwnDeviceLabel {
                Task { await self.handleOwnDeviceLabels() }
            }
        } catch {
            log.error("failed to process encrypted envelope: \(error)")
            handlePossiblePreKeyDesync(error)
        }
    }

    /// A `PreKeySignalMessage` referencing a prekey we no longer hold means the
    /// relay's published pool is out of sync with ours (usually after a
    /// reinstall). That envelope is lost, but we re-publish so future sessions
    /// work.
    private var didHealPreKeyPoolThisLaunch = false
    private static let preKeyDesyncCountKey = "prekey-desync-drop-count"

    private func handlePossiblePreKeyDesync(_ error: Error) {
        guard case StorageError.recordNotFound(let what) = error,
              what.contains("prekey") else { return }
        // Counted for diagnostics even if we've already healed this launch.
        incrementPreKeyDesyncCount()
        log.error("prekey pool desync detected (\(what)); scheduling replace-publish")
        guard !didHealPreKeyPoolThisLaunch else { return }
        didHealPreKeyPoolThisLaunch = true
        Task { [weak self] in
            guard let self else { return }
            do {
                try await maintainer.replacePublishedPool(api: api, engine: engine, allocator: allocator)
                log.info("prekey pool replace-publish completed after desync")
            } catch {
                // Let a later desync retry (next launch) if this attempt failed.
                self.didHealPreKeyPoolThisLaunch = false
                log.error("prekey pool replace-publish failed: \(error)")
            }
        }
    }

    private func incrementPreKeyDesyncCount() {
        let current = preKeyDesyncDropCount
        try? storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
            [.text(Self.preKeyDesyncCountKey), .blob(Data("\(current + 1)".utf8))]
        )
    }

    /// Envelopes dropped due to prekey-pool desync; shown in diagnostics when non-zero.
    var preKeyDesyncDropCount: Int {
        guard let data = try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(Self.preKeyDesyncCountKey)]
        ).first?.first?.data, let s = String(data: data, encoding: .utf8), let n = Int(s) else {
            return 0
        }
        return n
    }

    // MARK: - Blinded discovery

    /// Blinded discovery is unavailable on the server (no OPRF key). There is
    /// deliberately no fallback to the plaintext `by-username` lookup, which
    /// would reveal the username to the relay.
    enum DiscoveryError: LocalizedError {
        case unavailable
        var errorDescription: String? {
            "Private contact discovery isn’t available on this server right now. Please try again later."
        }
    }

    func resolveAccount(username: String) async throws -> String {
        guard let blinded = BlindedDiscovery.blind(username) else {
            throw RelayAPIError.malformedResponse
        }
        let evaluated: [Data]
        do {
            evaluated = try await api.directoryEvaluate(blinded: [blinded.element])
        } catch RelayAPIError.http(status: 503, _) {
            throw DiscoveryError.unavailable
        }
        guard let ev = evaluated.first,
              let token = BlindedDiscovery.token(for: blinded, evaluated: ev) else {
            throw RelayAPIError.malformedResponse
        }
        guard let match = try await api.directoryResolve(tokens: [token]).first else {
            throw RelayAPIError.http(status: 404, message: "no such user")
        }
        // The directory includes their access key, so even the first bundle
        // fetch is anonymous.
        if let accessKey = match.accessKey, match.accountId != credentials.accountId {
            rememberAccessKey(accessKey, for: match.accountId)
        }
        return match.accountId
    }

    /// Matches address-book emails against the directory. The relay learns
    /// which registered users matched but never sees any email in plaintext.
    func discoverContacts(emails: [String]) async throws -> [(email: String, accountId: String, username: String)] {
        let unique = Array(Set(emails))
        var blindeds: [BlindedDiscovery.Blinded] = []
        var emailForBlind: [String] = []
        for email in unique {
            guard let b = BlindedDiscovery.blind(email) else { continue }
            blindeds.append(b)
            emailForBlind.append(email)
        }
        guard !blindeds.isEmpty else { return [] }

        var results: [(email: String, accountId: String, username: String)] = []
        let chunkSize = 1024 // server batch cap
        var start = 0
        while start < blindeds.count {
            let end = min(start + chunkSize, blindeds.count)
            let chunkBlinds = Array(blindeds[start..<end])
            let chunkEmails = Array(emailForBlind[start..<end])
            let evaluated: [Data]
            do {
                evaluated = try await api.directoryEvaluate(blinded: chunkBlinds.map { $0.element })
            } catch RelayAPIError.http(status: 503, _) {
                throw DiscoveryError.unavailable
            }
            guard evaluated.count == chunkBlinds.count else { throw RelayAPIError.malformedResponse }
            var tokenToEmail: [Data: String] = [:]
            var tokens: [Data] = []
            for (i, b) in chunkBlinds.enumerated() {
                guard let token = BlindedDiscovery.token(for: b, evaluated: evaluated[i]) else { continue }
                tokenToEmail[token] = chunkEmails[i]
                tokens.append(token)
            }
            for m in try await api.directoryResolve(tokens: tokens) {
                if let email = tokenToEmail[m.token] {
                    results.append((email: email, accountId: m.accountId, username: m.username))
                }
            }
            start = end
        }
        return results
    }

    // MARK: - Sending

    /// Starts or reopens a conversation, resolving the username via blinded discovery.
    func startConversation(username: String) async throws -> String {
        let account = try await resolveAccount(username: username)
        let id = try storage.messages.conversation(withPeer: account, username: username)
        // Starting a chat with someone whose request is waiting accepts it.
        if conversations.first(where: { $0.id == id })?.isRequest == true { acceptMessageRequest(id) }
        refreshConversations()
        return id
    }

    // MARK: - Message requests

    /// Unaccepted chats someone else started, newest first.
    var messageRequests: [Conversation] { conversations.filter { $0.isRequest && !$0.archived } }

    func isMessageRequest(_ conversationId: String) -> Bool {
        conversations.first { $0.id == conversationId }?.isRequest ?? false
    }

    /// Whether we've accepted (or started) a 1:1 chat with `account`.
    private func hasAcceptedChat(with account: String) -> Bool {
        conversations.contains { !$0.isGroup && $0.peerAccount == account && !$0.isRequest }
    }

    /// Who may ring us: someone we've accepted a chat with, or a member of a
    /// group we've accepted. Anyone else is a message request.
    func isCallAllowed(from account: String) -> Bool {
        // From the database, not `conversations`: that list may not be loaded
        // yet (a cold launch from a VoIP push) or may lag a queue drain.
        let db = storage.database
        if let rows = try? db.query(
            "SELECT accepted FROM conversations WHERE peer_account = ? AND group_id IS NULL", [.text(account)]
        ), let accepted = rows.first?.first?.int64, accepted != 0 {
            return true
        }
        // No accepted 1:1 chat: a member of an accepted group we're still in
        // (someone in our group may also have a pending 1:1 request).
        let groupIds = ((try? db.query(
            "SELECT group_id FROM conversations WHERE group_id IS NOT NULL AND accepted = 1"
        )) ?? []).compactMap { $0.first?.string }
        return groupIds.contains { gid in
            guard let members = (try? storage.messages.group(id: gid))?.members else { return false }
            return members.contains(account) && members.contains(credentials.accountId)
        }
    }

    /// The 1:1 chat with `account`, started if there isn't one (Reply Privately).
    func directConversation(with account: String) -> String? {
        guard account != credentials.accountId, !isBlocked(account) else { return nil }
        if let id = oneToOneConversationId(withPeer: account) { return id }
        let id = try? storage.messages.conversation(withPeer: account, username: username(forAccount: account))
        refreshConversations()
        return id
    }

    /// The 1:1 chat with `account`, read from the database.
    func oneToOneConversationId(withPeer account: String) -> String? {
        (try? storage.database.query(
            "SELECT id FROM conversations WHERE peer_account = ? AND group_id IS NULL", [.text(account)]
        ).first?.first?.string) ?? nil
    }

    /// A call from a message request doesn't ring; it leaves a note in the
    /// request instead (never in an accepted chat).
    func noteCallFromRequest(_ account: String) {
        guard !isBlocked(account),
              let conversationId = try? storage.messages.conversation(withPeer: account, accepted: false),
              (try? storage.messages.isAccepted(conversationId: conversationId)) == false
        else { return }
        insertSystemLine("Missed call. Accept the request to get calls from them.", conversationId: conversationId)
    }

    /// Accepts a request: from now on the sender sees read receipts and typing,
    /// gets our profile, and media and links show.
    func acceptMessageRequest(_ conversationId: String) {
        guard let conv = conversations.first(where: { $0.id == conversationId }), conv.isRequest else { return }
        try? storage.messages.setConversationAccepted(conversationId, accepted: true)
        refreshConversations()
        refreshActiveMessages(ifShowing: conversationId)
        Task {
            if let groupId = conv.groupId, let group = try? storage.messages.group(id: groupId) {
                await distributeProfileToGroupMembersIfNeeded(group: group)
            } else {
                await sendMyProfileIfNeeded(toPeer: conv.peerAccount)
            }
            if activeConversationId == conversationId { markConversationRead(conversationId) }
        }
    }

    /// Unlike `sendMessage`, updates collapse into one bubble per sharer per
    /// conversation, locally and on the recipient (see EnvelopeProcessor).
    /// `wake`: false for the updates after the first, which only move the pin.
    func sendLiveLocation(_ body: String, in conversationId: String, wake: Bool = true) async {
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let locId = "liveloc:\(conversationId):\(credentials.accountId)"
        try? storage.messages.upsertLiveLocation(
            id: locId, conversationId: conversationId, isOutgoing: true,
            body: body, timestamp: timestamp, senderAccount: credentials.accountId
        )
        refreshConversations()
        refreshActiveMessages(ifShowing: conversationId)

        var content = Relay_Content_Content()
        content.text.body = body
        content.text.timestamp = timestamp
        content.senderAccountID = credentials.accountId
        content.senderDeviceID = credentials.deviceId
        do {
            if let group = group(for: conversationId) {
                content.groupID = group.id
                let data = try content.serializedData()
                for member in group.members where member != credentials.accountId && !isBlocked(member) {
                    try? await sendContent(data, toPeer: member, clientTimestamp: timestamp, wake: wake)
                }
            } else if let peer = try? peerAccount(for: conversationId),
                      peer != noteToSelfAccount, !isBlocked(peer) {
                try await sendContent(try content.serializedData(), toPeer: peer, clientTimestamp: timestamp, wake: wake)
            }
        } catch {
            log.warning("live location send failed: \(error)")
        }
    }

    func sendMessage(
        _ text: String,
        in conversationId: String,
        replyTo: QuotedMessage? = nil,
        attachments pending: [PendingAttachment] = [],
        staged: [StoredAttachment] = [],
        linkPreview: MessageStore.LinkPreview? = nil,
        silent: Bool = false
    ) async {
        if isMessageRequest(conversationId) { acceptMessageRequest(conversationId) }
        let group = try? groupForConversation(conversationId)
        if let group {
            // Announce-only: only admins may send.
            if group.isAnnounceOnly && !group.admins.contains(credentials.accountId) { return }
        } else {
            guard let peer = try? peerAccount(for: conversationId) else { return }
            // The chat UI hides the composer for blocked peers; this is a backstop.
            if isBlocked(peer) { return }
            // No material to the Relay team while a child safety or terrorism
            // report is open (the composer hides attachments too).
            // Voice messages still go: they're how someone explains.
            if isRelayOfficial(peer), blocksRelayAttachments,
               pending.contains(where: { !$0.contentType.hasPrefix("audio/") }) || !staged.isEmpty {
                for item in staged { stagedUploads.removeValue(forKey: item.id)?.cancel() }
                postRelayNotice(Self.relayAttachmentsBlockedText)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                await sendMessage(text, in: conversationId, replyTo: replyTo, linkPreview: linkPreview, silent: silent)
                return
            }

            // Note to Self: libsignal can't hold a session with its own address,
            // so store locally. Attachments stay sealed on-device.
            if peer == noteToSelfAccount {
                let ts = Int64(Date().timeIntervalSince1970 * 1000)
                // Kept on this device only: no upload needed.
                for item in staged { stagedUploads.removeValue(forKey: item.id)?.cancel() }
                var localAttachments: [StoredAttachment] = staged
                for item in pending {
                    guard let sealed = try? AttachmentCipher.seal(item.data) else { continue }
                    let attachId = UUID().uuidString
                    try? attachmentStore.write(sealed.ciphertext, for: attachId)
                    localAttachments.append(StoredAttachment(
                        id: attachId, key: sealed.key, digest: sealed.digest,
                        contentType: item.contentType, size: Int64(sealed.ciphertext.count),
                        filename: item.filename, width: item.width, height: item.height,
                        isDownloaded: true
                    ))
                }
                let noteId = UUID().uuidString
                _ = try? storage.messages.insertMessage(
                    id: noteId, conversationId: conversationId,
                    isOutgoing: true, body: text, timestamp: ts, status: .read,
                    replyTo: replyTo, attachments: localAttachments
                )
                if let linkPreview, text.contains(linkPreview.url) {
                    try? storage.messages.saveLinkPreview(linkPreview, messageId: noteId)
                }
                refreshConversations()
                refreshActiveMessages(ifShowing: conversationId)
                return
            }
        }

        // Store before any network work so a failed upload or send leaves a
        // retryable bubble instead of losing the message.
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let localId = UUID().uuidString
        let stored: [StoredAttachment]
        do {
            stored = try staged + sealLocally(pending)
            try storage.messages.insertMessage(
                id: localId, conversationId: conversationId, isOutgoing: true,
                body: text, timestamp: timestamp, status: .sending,
                replyTo: replyTo, attachments: stored,
                senderAccount: group == nil ? nil : credentials.accountId
            )
            // Only for a link that's still in what's sent.
            if let linkPreview, text.contains(linkPreview.url) {
                try? storage.messages.saveLinkPreview(linkPreview, messageId: localId)
            }
        } catch {
            log.error("send: could not store outgoing message: \(error)")
            sendErrorMessage = (error as? MessagingError)?.errorDescription
                ?? "This message couldn't be prepared. Please try again."
            return
        }
        refreshConversations()
        refreshActiveMessages(ifShowing: conversationId)

        // Undo Send: the bubble shows at once, but nothing leaves the phone
        // until the window has passed.
        if Self.undoSendEnabled {
            undoableSend = UndoableSend(messageId: localId, conversationId: conversationId,
                                        deadline: Date().addingTimeInterval(Self.undoSendSeconds))
            try? await Task.sleep(for: .seconds(Self.undoSendSeconds))
            if undoableSend?.messageId == localId { undoableSend = nil }
            if undoneSends.remove(localId) != nil { return }
        }
        // Opt-in random send delay (cover traffic).
        await applySendJitter()
        // Anything still held for this person goes first, so it stays in order.
        if group == nil, let peer = try? peerAccount(for: conversationId),
           waitingSends().contains(where: { $0.peer == peer }) {
            await resendWaitingSends(peer: peer, force: true)
        }
        await transmit(
            messageId: localId, conversationId: conversationId, body: text,
            timestamp: timestamp, replyTo: replyTo, attachments: stored, silent: silent
        )
    }

    // MARK: Undo Send

    static let undoSendKey = "relay.undoSend"
    static let undoSendSeconds = 5.0
    static var undoSendEnabled: Bool { UserDefaults.standard.bool(forKey: undoSendKey) }

    struct UndoableSend: Equatable {
        let messageId: String
        let conversationId: String
        let deadline: Date
    }

    /// The message still inside its undo window, if any.
    private(set) var undoableSend: UndoableSend?
    private var undoneSends: Set<String> = []

    /// Takes the message back before it goes out. Returns false if it
    /// already went.
    @discardableResult
    func undoSend(_ messageId: String) -> Bool {
        guard let pending = undoableSend, pending.messageId == messageId, pending.deadline > Date() else { return false }
        undoableSend = nil
        undoneSends.insert(messageId)
        if let message = (try? storage.messages.messages(in: pending.conversationId, limit: 50))?
            .first(where: { $0.id == messageId }) {
            for attachment in message.attachments { stagedUploads.removeValue(forKey: attachment.id)?.cancel() }
        }
        deleteMessage(messageId, in: pending.conversationId)
        return true
    }

    /// Keeps the original timestamp (receipts and quotes reference it) and skips
    /// group members an earlier attempt already reached.
    func retrySend(_ message: StoredMessage) async {
        guard message.isOutgoing, message.status == .failed else { return }
        try? storage.messages.updateStatus(messageId: message.id, status: .sending)
        refreshActiveMessages(ifShowing: message.conversationId)
        await transmit(
            messageId: message.id, conversationId: message.conversationId, body: message.body,
            timestamp: message.timestamp, replyTo: message.replyTo, attachments: message.attachments
        )
    }

    /// Set when a send can't even be queued (e.g. an oversized attachment);
    /// the chat shows it as an alert and clears it.
    var sendErrorMessage: String?

    /// Prefix for attachment ids that exist only on this device: sealed and
    /// cached, not yet uploaded. `uploadAttachments` swaps in the relay's id.
    nonisolated static let localAttachmentPrefix = "local-"

    /// The relay's caps (ciphertext adds 28 bytes): 25 MiB, or 95 MiB for
    /// Relay Supporters.
    static var maxAttachmentPlaintextBytes: Int {
        (Supporter.shared.hasAccountPerks ? 95 : 25) * 1024 * 1024
    }

    // MARK: Attachments staged in the composer

    /// Uploads started from the composer, by local attachment id. Sending
    /// waits for these instead of uploading again.
    private var stagedUploads: [String: Task<String, Error>] = [:]
    /// Upload progress (0 to 1) by attachment id, for the composer and bubbles.
    private(set) var uploadProgress: [String: Double] = [:]

    /// Seals an attachment off the main thread and starts uploading it right
    /// away, so it's usually on the relay by the time Send is pressed.
    func stageAttachment(_ item: PendingAttachment) async throws -> StoredAttachment {
        guard item.data.count <= Self.maxAttachmentPlaintextBytes else { throw MessagingError.attachmentTooLarge }
        let store = attachmentStore
        let id = Self.localAttachmentPrefix + UUID().uuidString
        let data = item.data
        let sealed = try await Task.detached(priority: .userInitiated) {
            let sealed = try AttachmentCipher.seal(data)
            try store.write(sealed.ciphertext, for: id)
            return sealed
        }.value
        let stored = StoredAttachment(
            id: id, key: sealed.key, digest: sealed.digest, contentType: item.contentType,
            size: Int64(sealed.ciphertext.count), filename: item.filename,
            width: item.width, height: item.height, isDownloaded: true
        )
        startStagedUpload(id: id, ciphertext: sealed.ciphertext)
        return stored
    }

    private func startStagedUpload(id: String, ciphertext: Data) {
        uploadProgress[id] = 0
        let api = api
        stagedUploads[id] = Task {
            defer { self.uploadProgress[id] = nil }
            return try await api.uploadAttachment(ciphertext) { fraction in
                Task { @MainActor in
                    if self.uploadProgress[id] != nil { self.uploadProgress[id] = fraction }
                }
            }
        }
    }

    /// Removed from the composer before sending. An upload already finished
    /// stays on the relay until its 14-day cleanup.
    func discardStagedAttachment(_ id: String) {
        stagedUploads.removeValue(forKey: id)?.cancel()
        uploadProgress[id] = nil
        attachmentStore.delete(id)
    }

    private func sealLocally(_ pending: [PendingAttachment]) throws -> [StoredAttachment] {
        let maxPlaintextBytes = Self.maxAttachmentPlaintextBytes
        return try pending.map { item in
            guard item.data.count <= maxPlaintextBytes else { throw MessagingError.attachmentTooLarge }
            let sealed = try AttachmentCipher.seal(item.data)
            let id = Self.localAttachmentPrefix + UUID().uuidString
            try attachmentStore.write(sealed.ciphertext, for: id)
            return StoredAttachment(
                id: id, key: sealed.key, digest: sealed.digest, contentType: item.contentType,
                size: Int64(sealed.ciphertext.count), filename: item.filename,
                width: item.width, height: item.height, isDownloaded: true
            )
        }
    }

    /// Uploads local-only attachments, renaming the row and cache entry to the
    /// relay's blob id. Already-uploaded ones are reused on retry.
    private func uploadAttachments(_ attachments: [StoredAttachment]) async throws -> [Relay_Content_AttachmentPointer] {
        // Every upload runs at once; each is one blob.
        var remoteIds: [String: Task<String, Error>] = [:]
        for attachment in attachments where attachment.id.hasPrefix(Self.localAttachmentPrefix) {
            let id = attachment.id
            if let staged = stagedUploads.removeValue(forKey: id) {
                remoteIds[id] = Task {
                    if let remote = try? await staged.value { return remote }
                    return try await self.upload(localId: id)
                }
            } else {
                remoteIds[id] = Task { try await self.upload(localId: id) }
            }
        }
        var pointers: [Relay_Content_AttachmentPointer] = []
        for attachment in attachments {
            var id = attachment.id
            if let task = remoteIds[id] {
                let remoteId = try await task.value
                try attachmentStore.move(id, to: remoteId)
                try storage.database.run(
                    "UPDATE attachments SET id = ? WHERE id = ?", [.text(remoteId), .text(id)]
                )
                id = remoteId
            }
            var pointer = Relay_Content_AttachmentPointer()
            pointer.id = id
            pointer.key = attachment.key
            pointer.digest = attachment.digest
            pointer.contentType = attachment.contentType
            pointer.size = UInt64(attachment.size)
            if let filename = attachment.filename { pointer.filename = filename }
            pointer.width = UInt32(attachment.width)
            pointer.height = UInt32(attachment.height)
            pointers.append(pointer)
        }
        return pointers
    }

    /// Uploads a sealed local attachment, reporting progress for its bubble.
    private func upload(localId id: String) async throws -> String {
        let ciphertext = try attachmentStore.read(id)
        uploadProgress[id] = 0
        defer { uploadProgress[id] = nil }
        return try await api.uploadAttachment(ciphertext) { fraction in
            Task { @MainActor in
                if self.uploadProgress[id] != nil { self.uploadProgress[id] = fraction }
            }
        }
    }

    /// Marks the message sent, or failed for `retrySend`.
    private func transmit(
        messageId: String, conversationId: String, body: String, timestamp: Int64,
        replyTo: QuotedMessage?, attachments: [StoredAttachment], silent: Bool = false
    ) async {
        markSendPending(messageId, true)
        do {
            var content = Relay_Content_Content()
            content.text.body = body
            content.text.timestamp = timestamp
            // Send Without Sound: their notification arrives quietly.
            if silent { content.text.silent = true }
            if let replyTo {
                content.text.quote.targetTimestamp = replyTo.targetTimestamp
                content.text.quote.author = replyTo.author
                content.text.quote.text = replyTo.text
            }
            content.text.attachments = try await uploadAttachments(attachments)
            if let preview = try? storage.messages.linkPreview(messageId: messageId) {
                content.text.preview.url = preview.url
                content.text.preview.title = preview.title
                if let image = preview.image { content.text.preview.image = image }
            }
            content.senderAccountID = credentials.accountId
            content.senderDeviceID = credentials.deviceId
            let disappearSecs = conversations.first(where: { $0.id == conversationId })?.disappearingSeconds ?? 0
            if disappearSecs > 0 { content.expiresAfterMs = disappearSecs * 1000 }

            if let group = try? groupForConversation(conversationId) {
                content.groupID = group.id
                try await transmitToGroup(content, group: group, messageId: messageId, timestamp: timestamp)
                try storage.messages.updateStatus(messageId: messageId, status: .sent)
                markSendPending(messageId, false)
                // The group fan-out excludes our own account.
                await sendSyncToOwnDevices(content: content, peer: group.id, timestamp: timestamp)
            } else {
                guard let peer = try peerAccount(for: conversationId) else {
                    throw GroupError.notFound
                }
                Task { await sendMyProfileIfNeeded(toPeer: peer) }
                if attachments.isEmpty {
                    // Kept until it's gone, over whichever route works.
                    markSendPending(messageId, false)
                    if try await deliverText(try content.serializedData(), messageId: messageId, toPeer: peer, timestamp: timestamp) {
                        clearWaiting(messageId)
                        donateInteraction(peerAccount: peer, conversationId: conversationId)
                    } else if waitingSends().contains(where: { $0.id == messageId }) {
                        // Already waiting for them to sign in, which has its
                        // own, longer limit.
                        try storage.deliveryQueue.remove(id: messageId)
                        try storage.messages.updateStatus(messageId: messageId, status: .waiting)
                        refreshActiveMessages(ifShowing: conversationId)
                        return
                    }
                    await sendSyncToOwnDevices(content: content, peer: peer, timestamp: timestamp)
                    refreshConversations()
                    refreshActiveMessages(ifShowing: conversationId)
                    return
                }
                try await sendContent(try content.serializedData(), toPeer: peer, clientTimestamp: timestamp)
                try storage.messages.updateStatus(messageId: messageId, status: .sent)
                markSendPending(messageId, false)
                clearWaiting(messageId)
                donateInteraction(peerAccount: peer, conversationId: conversationId)
                await sendSyncToOwnDevices(content: content, peer: peer, timestamp: timestamp)
            }
        } catch {
            noteSendFailed(error, messageId: messageId, conversationId: conversationId)
        }
        refreshConversations()
        refreshActiveMessages(ifShowing: conversationId)
    }

    /// Shows why a message didn't go, and arranges another try if one could help.
    func noteSendFailed(_ error: Error, messageId: String, conversationId: String) {
        let isGroup = group(for: conversationId) != nil
        if !isGroup, Self.isRecipientSignedOut(error) {
            // Nobody to encrypt for: hold it here until they sign in.
            log.info("send held: recipient has no device signed in")
            try? storage.messages.updateStatus(messageId: messageId, status: .waiting)
            markSendPending(messageId, false)
            if let peer = try? peerAccount(for: conversationId) {
                markWaiting(messageId, peer: peer)
                // Their old devices are gone; fetch fresh ones next time.
                try? storeKnownDevices([], ofPeer: peer)
            }
            return
        }
        if let changed = error as? SafetyNumberChangedError, waitingSends().contains(where: { $0.id == messageId }) {
            // They've signed in again with a new key the directory hasn't
            // confirmed yet (it does within minutes) or that needs accepting:
            // keep holding it. It goes once the key is confirmed or accepted.
            log.info("held send: their new key isn't confirmed yet")
            try? storage.messages.updateStatus(messageId: messageId, status: .waiting)
            markSendPending(messageId, false)
            noteBlockedSafetyWarning(peer: changed.peer)
            return
        }
        log.error("send failed: \(error)")
        try? storage.messages.updateStatus(messageId: messageId, status: .failed)
        if !Self.isTransientSendError(error) { clearWaiting(messageId) }
        if Self.isTransientSendError(error) {
            // Resent by itself once the connection is back; Retry still works.
            Task {
                try? await Task.sleep(for: .seconds(15))
                await self.resendPendingSends()
            }
        } else {
            markSendPending(messageId, false)
        }
        if isGroup {
            // A group send stops at a member whose key changed; the group
            // thread names them (groupMembersWithChangedSafetyNumbers).
            let changed = groupMembersWithChangedSafetyNumbers(conversationId)
            if !changed.isEmpty {
                safetyLog.notice("showing group safety number warning for \(changed.map { DebugLog.shared.tag(peer: $0) }.joined(separator: ","))")
                blockedSafetyWarningConversationId = conversationId
            }
        } else if let safetyError = error as? SafetyNumberChangedError {
            noteBlockedSafetyWarning(peer: safetyError.peer)
        }
    }

    // MARK: Waiting for the recipient to sign in

    /// A message held because its recipient had no device signed in. The
    /// relay can't keep it for them: it's encrypted for specific devices, and
    /// there were none. This phone tries again until one signs in.
    struct WaitingSend: Codable, Equatable {
        let id: String
        let peer: String
        /// When it first had to wait (unix ms).
        let since: Int64
    }

    private static let waitingSendsKey = "send.waiting"
    /// How long a message waits before it's marked Not Delivered.
    static let waitingGiveUp: TimeInterval = 30 * 24 * 3600
    /// How often one person's devices are checked, at most.
    private static let waitingCheckEvery: TimeInterval = 5 * 60

    private var waitingCheckedAt: [String: Date] = [:]
    private var isResendingWaiting = false
    private var waitingChecks: Task<Void, Never>?

    /// The other person in a one-to-one chat (nil for groups).
    func peerAccountIfDirect(_ conversationId: String) -> String? {
        guard group(for: conversationId) == nil else { return nil }
        return (try? peerAccount(for: conversationId)) ?? nil
    }

    /// The relay's answer for an account with no device signed in.
    static func isRecipientSignedOut(_ error: Error) -> Bool {
        if case RelayAPIError.http(404, let message) = error { return message.contains("no devices") }
        return false
    }

    func waitingSends() -> [WaitingSend] {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(Self.waitingSendsKey)]).first?.first?.data) ?? nil
        else { return [] }
        return (try? JSONDecoder().decode([WaitingSend].self, from: data)) ?? []
    }

    private func saveWaitingSends(_ list: [WaitingSend]) {
        guard let data = try? JSONEncoder().encode(Array(list.suffix(500))) else { return }
        try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                  [.text(Self.waitingSendsKey), .blob(data)])
    }

    func markWaiting(_ messageId: String, peer: String) {
        var list = waitingSends()
        guard !list.contains(where: { $0.id == messageId }) else { return }
        list.append(WaitingSend(id: messageId, peer: peer, since: Int64(Date().timeIntervalSince1970 * 1000)))
        saveWaitingSends(list)
    }

    func clearWaiting(_ messageId: String) {
        let list = waitingSends()
        guard list.contains(where: { $0.id == messageId }) else { return }
        saveWaitingSends(list.filter { $0.id != messageId })
    }

    /// Checks every so often while connected (connecting and background
    /// refresh check too).
    private func startWaitingChecks() {
        guard waitingChecks == nil else { return }
        waitingChecks = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.waitingCheckEvery))
                guard let self, self.connectionState == .connected else { continue }
                await self.resendWaitingSends()
            }
        }
    }

    /// Tries held messages again, oldest first, one person at a time; stops
    /// for a person at the first message that still has to wait. A message
    /// waiting longer than `waitingGiveUp` becomes Not Delivered. `force`
    /// skips the five-minute spacing (sending to them, or Try Now).
    func resendWaitingSends(peer only: String? = nil, force: Bool = false) async {
        guard !isResendingWaiting else { return }
        isResendingWaiting = true
        defer { isResendingWaiting = false }
        let list = waitingSends()
        guard !list.isEmpty else { return }
        let giveUpBefore = Int64(Date().addingTimeInterval(-Self.waitingGiveUp).timeIntervalSince1970 * 1000)
        var touched = Set<String>()
        var byPeer: [String: [WaitingSend]] = [:]
        for item in list {
            if item.since < giveUpBefore {
                if let row = try? storage.database.query(
                    "SELECT conversation_id, status FROM messages WHERE id = ?", [.text(item.id)]).first,
                   row[1].string == MessageStatus.waiting.rawValue {
                    try? storage.messages.updateStatus(messageId: item.id, status: .failed)
                    if let c = row[0].string { touched.insert(c) }
                }
                clearWaiting(item.id)
                continue
            }
            byPeer[item.peer, default: []].append(item)
        }
        for (peer, items) in byPeer {
            if let only, only != peer { continue }
            if !force, let last = waitingCheckedAt[peer], Date().timeIntervalSince(last) < Self.waitingCheckEvery { continue }
            waitingCheckedAt[peer] = Date()
            var ready: [(WaitingSend, StoredMessage)] = []
            for item in items {
                guard let row = try? storage.database.query(
                    "SELECT conversation_id, status FROM messages WHERE id = ? AND is_outgoing = 1", [.text(item.id)]).first,
                    let conversationId = row[0].string,
                    // Interrupted mid-retry (the app closed) leaves it failed.
                    row[1].string == MessageStatus.waiting.rawValue || row[1].string == MessageStatus.failed.rawValue,
                    let message = (try? storage.messages.messages(in: conversationId, limit: 1000))?
                        .first(where: { $0.id == item.id })
                else { clearWaiting(item.id); continue }
                ready.append((item, message))
            }
            for (_, message) in ready.sorted(by: { $0.1.timestamp < $1.1.timestamp }) {
                try? storage.messages.updateStatus(messageId: message.id, status: .sending)
                refreshActiveMessages(ifShowing: message.conversationId)
                await transmit(
                    messageId: message.id, conversationId: message.conversationId, body: message.body,
                    timestamp: message.timestamp, replyTo: message.replyTo, attachments: message.attachments
                )
                touched.insert(message.conversationId)
                // Still nobody signed in: the rest wait too.
                if waitingSends().contains(where: { $0.id == message.id }),
                   let row = try? storage.database.query("SELECT status FROM messages WHERE id = ?", [.text(message.id)]).first,
                   row[0].string != MessageStatus.sent.rawValue {
                    break
                }
            }
        }
        if !touched.isEmpty {
            refreshConversations()
            for c in touched { refreshActiveMessages(ifShowing: c) }
        }
    }

    // MARK: Automatic resend

    private static let pendingSendsKey = "send.pending"

    /// Messages `transmit` started and hasn't finished: a send cut off by a
    /// network drop or the app being closed is resent when the relay is back.
    private func pendingSendIds() -> [String] {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(Self.pendingSendsKey)]).first?.first?.data) ?? nil
        else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    func markSendPending(_ messageId: String, _ pending: Bool) {
        var ids = pendingSendIds().filter { $0 != messageId }
        if pending { ids.append(messageId) }
        guard let data = try? JSONEncoder().encode(Array(ids.suffix(200))) else { return }
        try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                  [.text(Self.pendingSendsKey), .blob(data)])
    }

    /// Worth trying again by itself: the network or relay, not the message.
    static func isTransientSendError(_ error: Error) -> Bool {
        switch error {
        case is SafetyNumberChangedError, is MessagingError, is GroupError: return false
        case RelayAPIError.http(let status, _): return status == 408 || status >= 500
        default: return true
        }
    }

    /// Resends failed messages that were cut off rather than refused, up to a
    /// few times each per run and only for a day, so a message never goes out
    /// long after the moment it was written for.
    func resendPendingSends() async {
        guard !isResendingPendingSends else { return }
        isResendingPendingSends = true
        defer { isResendingPendingSends = false }
        let cutoff = Int64(Date().addingTimeInterval(-24 * 3600).timeIntervalSince1970 * 1000)
        for id in pendingSendIds() {
            guard let row = try? storage.database.query(
                "SELECT conversation_id, timestamp, status FROM messages WHERE id = ? AND is_outgoing = 1",
                [.text(id)]).first,
                let conversationId = row[0].string, let timestamp = row[1].int64
            else { markSendPending(id, false); continue }
            guard row[2].string == MessageStatus.failed.rawValue else {
                if row[2].string != MessageStatus.sending.rawValue { markSendPending(id, false) }
                continue
            }
            let attempts = autoResendAttempts[id, default: 0]
            guard timestamp > cutoff, attempts < 5 else { markSendPending(id, false); continue }
            guard let message = (try? storage.messages.messages(in: conversationId, limit: 500))?
                .first(where: { $0.id == id }) else { markSendPending(id, false); continue }
            autoResendAttempts[id] = attempts + 1
            await retrySend(message)
        }
    }

    /// Fails sends interrupted by the app being killed, so they offer Retry.
    /// Texts in the delivery queue go by themselves instead.
    private func failInterruptedSends() {
        try? storage.database.run(
            """
            UPDATE messages SET status = ? WHERE is_outgoing = 1 AND status = ?
               AND id NOT IN (SELECT message_id FROM delivery_queue WHERE message_id IS NOT NULL)
            """,
            [.text(MessageStatus.failed.rawValue), .text(MessageStatus.sending.rawValue)]
        )
    }

    /// Best-effort. Bypasses sendContent to exclude this device and skip the
    /// identity acknowledgement check (own devices are trusted).
    /// Runs `work` after a random delay, under a background task so the delay
    /// can't strand it. Receipts and sync copies sent the instant a message
    /// arrives or leaves would let anyone watching the relay pair the two
    /// sealed sends by timing; the jitter blurs that link. Returns at once.
    private struct DeferredSend {
        var due: Date
        let work: @MainActor () async -> Void
    }
    private var deferredSends: [DeferredSend] = []
    private var deferredRunner: Task<Void, Never>?
    private var deferredBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// Queues `work` to run after a random delay. The queue runs in order, so
    /// sync copies can't overtake each other (an unsend arriving before its
    /// message would be lost on the other device). Runs under a background
    /// task; going to the background or running out of time sends everything
    /// at once (flushDeferredSends).
    private func afterTimingJitter(seconds range: ClosedRange<Double>, _ work: @escaping @MainActor () async -> Void) {
        deferredSends.append(DeferredSend(due: Date().addingTimeInterval(Double.random(in: range)), work: work))
        guard deferredRunner == nil else { return }
        if deferredBackgroundTask == .invalid {
            deferredBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "relay-deferred-sends") { [weak self] in
                // Out of time: send the rest now, then let go.
                self?.flushDeferredSends()
                self?.endDeferredBackgroundTask()
            }
        }
        deferredRunner = Task { @MainActor [weak self] in
            while let self, !self.isShutDown, let next = self.deferredSends.first {
                if next.due > Date() {
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }
                self.deferredSends.removeFirst()
                await next.work()
            }
            self?.deferredRunner = nil
            self?.endDeferredBackgroundTask()
        }
    }

    /// Sends everything waiting without its delay (app going to the background).
    func flushDeferredSends() {
        let now = Date()
        for i in deferredSends.indices { deferredSends[i].due = now }
    }

    private func endDeferredBackgroundTask() {
        guard deferredBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(deferredBackgroundTask)
        deferredBackgroundTask = .invalid
    }

    /// Receipts waiting to go out, merged per recipient so a burst of messages
    /// gets one receipt rather than one each.
    private struct ReceiptKey: Hashable {
        let type: Relay_Content_ReceiptMessage.TypeEnum
        let peer: String
        let groupId: String?
    }
    private var pendingReceipts: [ReceiptKey: [Int64]] = [:]

    /// The last sync copy queued; each one waits for the one before, so they
    /// arrive in order (an unsend can't overtake its message).
    private var syncSendTail: Task<Void, Never>?
    /// When this device last fetched its own device list for sync copies.
    private var ownDevicesRefreshedAt: Date?

    /// Sends a copy to our other devices straight away, so a chat open on
    /// another device shows the message as soon as it's sent.
    private func sendSyncToOwnDevices(
        content: Relay_Content_Content,
        peer: String,
        timestamp: Int64
    ) async {
        let previous = syncSendTail
        syncSendTail = Task { @MainActor [weak self] in
            let background = UIApplication.shared.beginBackgroundTask(withName: "relay-sync-copy")
            defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
            await previous?.value
            await self?.sendSyncToOwnDevicesNow(content: content, peer: peer, timestamp: timestamp)
        }
    }

    private func sendSyncToOwnDevicesNow(
        content: Relay_Content_Content,
        peer: String,
        timestamp: Int64
    ) async {
        var sync = content
        sync.syncRecipient = peer
        guard let data = try? sync.serializedData() else { return }
        await deliver(DeliveryQueue.Item(peer: credentials.accountId, kind: .sync, content: data, clientTimestamp: timestamp))
    }

    /// Sends a sync copy, or throws if it couldn't go now.
    func sendSyncCopy(_ data: Data, timestamp: Int64) async throws {
        let padded = try ContentPadding.pad(data)

        // Fetched fresh every few minutes to catch newly linked devices (a
        // sealed send can't tell us about them), not before every copy.
        var devices: [PeerDevice]
        do {
            if ownDevicesRefreshedAt.map({ Date().timeIntervalSince($0) > 300 }) ?? true {
                try await refreshSessions(withPeer: credentials.accountId)
                ownDevicesRefreshedAt = Date()
            }
            // Not knownMailboxDevices: an empty list (no other devices) isn't an error.
            devices = knownDevices(ofPeer: credentials.accountId)
                .filter { $0.id != credentials.deviceId && !($0.mailboxId ?? "").isEmpty }
        } catch {
            log.warning("self-sync: resolve own devices failed: \(error)")
            throw error
        }
        guard !devices.isEmpty else {
            log.debug("self-sync: no other own devices to sync to")
            return
        }
        do {
            // Sealed too: an authenticated self-send alongside a sealed send
            // would reveal the sender.
            if sealedSenderEnabled, await recipientSupportsSealed(credentials.accountId) {
                // Our own devices show nothing for a sync copy: no push.
                try await sendContentSealed(
                    padded, toPeer: credentials.accountId,
                    clientTimestamp: timestamp, ephemeral: false, noPush: true
                )
                log.debug("self-sync: sealed to \(devices.count) own device(s)")
                return
            }
            let payloads = try buildMailboxPayloads(padded, forPeer: credentials.accountId, devices: devices)
            let outcome = try await sendMailboxPayloads(payloads, clientTimestamp: timestamp, noPush: true)
            log.debug("self-sync: sent to \(devices.count) own device(s), outcome \(String(describing: outcome))")
        } catch {
            log.warning("self-sync: send failed: \(error)")
            throw error
        }
    }

    // MARK: - Groups

    /// Sentinel sender for locally-inserted group system lines.
    static let systemSender = "__system__"
    /// Note to Self uses the user's own account id.
    var noteToSelfAccount: String { credentials.accountId }

    /// Peer id of the local, read-only "Relay" chat, used until the Relay Team
    /// account exists. The `relay` username is reserved server-side so it
    /// can't be impersonated.
    static let relayLocalAccount = "relay.official"
    static let relayOfficialUsername = "relay"
    /// The official Relay chat's peer: the Relay Team account (`RelayTeam`)
    /// once it exists, so the chat is a real, end-to-end encrypted one; the
    /// local read-only chat before that, and on the team's own devices.
    var relayOfficialAccount: String {
        if let team = RelayTeam.accountId, team != credentials.accountId { return team }
        return Self.relayLocalAccount
    }
    /// Whether the official chat is the Relay Team's, so it can be replied to.
    var relayTeamChat: Bool { relayOfficialAccount != Self.relayLocalAccount }
    /// The official chat's peer, under either id.
    func isRelayOfficial(_ account: String) -> Bool {
        account == Self.relayLocalAccount || account == relayOfficialAccount
    }

    func group(for conversationId: String) -> StoredGroup? {
        try? groupForConversation(conversationId)
    }

    /// Groups shared with a peer, computed from local rosters.
    func mutualGroups(with account: String) -> [(id: String, name: String)] {
        conversations.compactMap { conv in
            guard conv.isGroup,
                  let g = group(for: conv.id),
                  g.members.contains(account) else { return nil }
            return (conv.id, g.name)
        }
    }

    /// "You", then nickname, then username, then a short account prefix.
    /// Cached to keep DB reads out of render.
    func displayName(forAccount account: String) -> String {
        if isRelayOfficial(account) { return "Relay" }
        if account == credentials.accountId { return "You" }
        if account.hasPrefix(Self.importedSenderPrefix) { return String(account.dropFirst(Self.importedSenderPrefix.count)) }
        if let cached = nameCache[account] { return cached }
        let name = resolveDisplayName(forAccount: account)
        if nameCache.count >= 500 { nameCache.removeAll() }
        nameCache[account] = name
        return name
    }

    private func resolveDisplayName(forAccount account: String) -> String {
        if let nick = nickname(forAccount: account) { return nick }
        // The name saved in the user's own Contacts, as people expect from a phone.
        if let link = contactLink(forAccount: account), !link.name.isEmpty { return link.name }
        if let stored = (try? storage.messages.peerProfile(account: account)) ?? nil,
           let name = stored.displayName, !name.isEmpty { return name }
        if let name = username(forAccount: account) { return name }
        return String(account.prefix(8))
    }

    // MARK: - Contact links

    private static let contactLinkPrefix = "contact-link:"

    /// The address-book contact this account matched in contact discovery, if any.
    /// Kept only in the encrypted database.
    func contactLink(forAccount account: String) -> ContactLink? {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(Self.contactLinkPrefix + account)]
        ).first?.first?.data) ?? nil else { return nil }
        return try? JSONDecoder().decode(ContactLink.self, from: data)
    }

    /// Records discovery matches (account id → contact). Replaces earlier links
    /// for those accounts; others are kept.
    func saveContactLinks(_ links: [String: ContactLink]) {
        guard !links.isEmpty else { return }
        for (account, link) in links {
            guard let data = try? JSONEncoder().encode(link) else { continue }
            try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                      [.text(Self.contactLinkPrefix + account), .blob(data)])
            nameCache[account] = nil
            avatarCache[account] = nil
        }
        refreshConversations()
    }

    /// The account whose linked contact has this number (E.164).
    func account(forLinkedPhone e164: String) -> String? {
        let rows = (try? storage.database.query(
            "SELECT key, value FROM kv WHERE key LIKE ?", [.text(Self.contactLinkPrefix + "%")]
        )) ?? []
        for row in rows {
            guard let key = row.first?.string, let data = row.dropFirst().first?.data,
                  let link = try? JSONDecoder().decode(ContactLink.self, from: data) else { continue }
            if link.phones.contains(e164) { return String(key.dropFirst(Self.contactLinkPrefix.count)) }
        }
        return nil
    }

    /// The username only, without nickname or prefix fallback.
    func username(forAccount account: String) -> String? {
        if let cached = cachedUsername(account) { return cached }
        return (try? storage.database.query(
            "SELECT peer_username FROM conversations WHERE peer_account = ?", [.text(account)]
        ).first?.first?.string) ?? nil
    }

    /// User-set display-name override, stored in kv by account id.
    func nickname(forAccount account: String) -> String? {
        (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text("nick:\(account)")]
        ).first?.first?.data).flatMap { $0 }.flatMap { String(bytes: $0, encoding: .utf8) }
    }

    /// An empty name clears the override.
    func setNickname(_ name: String?, forAccount account: String) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            try? storage.database.run(
                "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                [.text("nick:\(account)"), .blob(Data(trimmed.utf8))]
            )
        } else {
            try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text("nick:\(account)")])
        }
        nameCache[account] = nil
        refreshConversations()
        if let id = activeConversationId { refreshActiveMessages(ifShowing: id) }
    }

    // MARK: - Own profile

    /// Stored locally in kv.
    var myDisplayName: String? {
        (try? storage.database.query(
            "SELECT value FROM kv WHERE key = 'me:name'"
        ).first?.first?.data).flatMap { $0 }.flatMap { String(bytes: $0, encoding: .utf8) }
    }

    /// Reserved names are refused, except on the Relay Team account itself,
    /// which may call itself Relay.
    func isNameReservedForMe(_ name: String) -> Bool {
        ReservedNames.isReserved(name) && !RelayTeam.isTeam(credentials.accountId)
    }

    func setMyDisplayName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Peers would blank it anyway (ProfileText.name).
        guard !trimmed.isEmpty, trimmed != myDisplayName, !isNameReservedForMe(trimmed) else { return }
        try? storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES ('me:name', ?)",
            [.blob(Data(trimmed.utf8))]
        )
        bumpMyProfileRevision()
    }

    /// Already downscaled by the caller. Stored locally in kv.
    var myAvatarData: Data? {
        try? readMyAvatar()
    }

    /// Our photo, nil if we have none; throws if the database couldn't be
    /// read, so a profile isn't sent out without a photo we do have.
    func readMyAvatar() throws -> Data? {
        try storage.database.query("SELECT value FROM kv WHERE key = 'me:avatar'").first?.first?.data ?? nil
    }

    func setMyAvatarData(_ data: Data?) {
        if let data {
            try? storage.database.run(
                "INSERT OR REPLACE INTO kv (key, value) VALUES ('me:avatar', ?)",
                [.blob(data)]
            )
        } else {
            try? storage.database.run("DELETE FROM kv WHERE key = 'me:avatar'")
        }
        bumpMyProfileRevision()
    }

    /// Status and bio are stored locally in UserDefaults.
    var myStatus: String { UserDefaults.standard.string(forKey: "my.profile.status") ?? "" }
    var myBio: String { UserDefaults.standard.string(forKey: "my.profile.bio") ?? "" }

    var myLinks: [ProfileLink] {
        Self.decodeLinks(UserDefaults.standard.string(forKey: "my.profile.links"))
    }

    // MARK: Phone and email on the profile (off unless chosen)

    static let showPhoneKey = "my.profile.showPhone"
    static let showEmailKey = "my.profile.showEmail"
    /// The address shared while Show Email is on, taken from the account when
    /// it's turned on and kept in step when the account's email changes.
    static let sharedEmailKey = "my.profile.email"

    var showsPhoneOnProfile: Bool { UserDefaults.standard.bool(forKey: Self.showPhoneKey) }
    var showsEmailOnProfile: Bool { UserDefaults.standard.bool(forKey: Self.showEmailKey) }

    /// What contacts get: "" unless shown, and unless there is one.
    var myProfilePhone: String {
        guard showsPhoneOnProfile else { return "" }
        return ProfileText.phone(UserDefaults.standard.string(forKey: Self.phoneNumberKey) ?? "") ?? ""
    }
    var myProfileEmail: String {
        guard showsEmailOnProfile else { return "" }
        return ProfileText.email(UserDefaults.standard.string(forKey: Self.sharedEmailKey) ?? "") ?? ""
    }

    /// Turns showing the phone number or email on the profile on or off;
    /// contacts get the change with the next profile update.
    func setProfileContactVisibility(showPhone: Bool, showEmail: Bool, email: String?) {
        let oldPhone = myProfilePhone, oldEmail = myProfileEmail
        UserDefaults.standard.set(showPhone, forKey: Self.showPhoneKey)
        UserDefaults.standard.set(showEmail, forKey: Self.showEmailKey)
        if let email { UserDefaults.standard.set(email, forKey: Self.sharedEmailKey) }
        if !showEmail { UserDefaults.standard.removeObject(forKey: Self.sharedEmailKey) }
        if myProfilePhone != oldPhone || myProfileEmail != oldEmail { bumpMyProfileRevision() }
    }

    /// The account's phone number or email changed (or went): contacts who
    /// were shown the old one get the new one, or none.
    func accountContactChanged(email: String?? = .none) {
        let oldEmail = myProfileEmail
        if case .some(let newEmail) = email {
            if let newEmail, showsEmailOnProfile {
                UserDefaults.standard.set(newEmail, forKey: Self.sharedEmailKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.sharedEmailKey)
                UserDefaults.standard.set(false, forKey: Self.showEmailKey)
            }
        }
        if showsPhoneOnProfile || myProfileEmail != oldEmail { bumpMyProfileRevision() }
    }

    /// Bumps the profile revision if anything changed, so peers get the update.
    func setMyProfileText(status: String, bio: String, links: [ProfileLink]) {
        let s = status.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = bio.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = links
            .map { ProfileLink(label: $0.label.trimmingCharacters(in: .whitespacesAndNewlines),
                               url: $0.url.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.label.isEmpty || !$0.url.isEmpty }
        let newLinksJSON = Self.encodeLinks(cleaned)
        let oldLinksJSON = UserDefaults.standard.string(forKey: "my.profile.links") ?? ""
        guard s != myStatus || b != myBio || newLinksJSON != oldLinksJSON else { return }
        UserDefaults.standard.set(s, forKey: "my.profile.status")
        UserDefaults.standard.set(b, forKey: "my.profile.bio")
        UserDefaults.standard.set(newLinksJSON, forKey: "my.profile.links")
        bumpMyProfileRevision()
    }

    /// Links persist as JSON, in UserDefaults for self and the profiles table for peers.
    static func decodeLinks(_ json: String?) -> [ProfileLink] {
        guard let json, let data = json.data(using: .utf8),
              let links = try? JSONDecoder().decode([ProfileLink].self, from: data) else { return [] }
        return links
    }

    static func encodeLinks(_ links: [ProfileLink]) -> String {
        guard !links.isEmpty, let data = try? JSONEncoder().encode(links),
              let s = String(data: data, encoding: .utf8) else { return "" }
        return s
    }

    // MARK: - Profile distribution

    /// Bumped on every profile change. Peers keep the newest revision, and a
    /// bump re-arms sending to every peer.
    var myProfileRevision: Int64 {
        readKVInt("me:rev")
    }

    private func bumpMyProfileRevision() {
        writeKVInt("me:rev", Int64(Date().timeIntervalSince1970 * 1000))
        // The cached avatar upload belongs to the old revision.
        try? storage.database.run("DELETE FROM kv WHERE key IN ('me:aptr', 'me:aptrrev')")
        distributeProfileUpdate()
        Task { await uploadMyProfile() }
    }

    /// Sends the updated profile to every DM peer and group member.
    func distributeProfileUpdate() {
        let accepted = conversations.filter { !$0.isRequest }
        let dmPeers = accepted
            .filter { !$0.isGroup }
            .compactMap { $0.peerAccount.isEmpty ? nil : $0.peerAccount }
        // group_state is keyed by group id, not conversation id.
        let groupMembers: [String] = accepted
            .compactMap { $0.groupId }
            .compactMap { try? storage.messages.group(id: $0) }
            .flatMap { $0.members }
        let excluded: Set<String> = [credentials.accountId, Self.relayLocalAccount]
        let allPeers = Set(dmPeers + groupMembers)
            .filter { !excluded.contains($0) && !isBlocked($0) }
        guard !allPeers.isEmpty else { return }
        Task {
            for peer in allPeers {
                await sendMyProfileIfNeeded(toPeer: peer)
            }
        }
    }

    /// Sends our profile if the peer hasn't received this revision.
    private func sendMyProfileIfNeeded(toPeer account: String) async {
        // Someone we blocked gets no name, photo or bio, even through a group.
        if isBlocked(account) { return }
        // A requester gets our name and photo only once we accept, unless we
        // share an accepted group with them.
        if (try? storage.messages.isMessageRequest(peer: account)) == true {
            let inAcceptedGroup = conversations.contains { conv in
                guard !conv.isRequest, let gid = conv.groupId else { return false }
                return (try? storage.messages.group(id: gid))?.members.contains(account) == true
            }
            if !inAcceptedGroup { return }
        }
        guard profileNeedsSending(to: account) else { return }
        let rev = max(myProfileRevision, 1)
        let accessKey = ownAccessKey()
        do {
            var content = Relay_Content_Content()
            content.profile.displayName = myDisplayName ?? ""
            content.profile.timestamp = rev
            if let accessKey { content.profile.accessKey = accessKey }
            let profileKey = myProfileKey
            content.profile.profileKey = profileKey
            content.profile.wantsProfile = peerProfileKey(account) == nil
            content.profile.status = myStatus
            content.profile.bio = myBio
            content.profile.phone = myProfilePhone
            content.profile.email = myProfileEmail
            content.profile.links = myLinks.map {
                var l = Relay_Content_ProfileLink()
                l.label = $0.label
                l.url = $0.url
                return l
            }
            if let pointer = try await currentAvatarPointer() {
                content.profile.avatar = pointer
            }
            try await sendContent(try content.serializedData(), toPeer: account, clientTimestamp: rev, wake: false)
            writeKVInt("pfsent:\(account)", rev)
            if let accessKey { writeKVInt("pfak:\(account)", Self.accessKeyTag(accessKey)) }
            writeKVInt("pfpk:\(account)", Self.accessKeyTag(profileKey))
        } catch {
            log.error("profile send failed: \(error)")
        }
    }

    /// Sent at least once (revision 1) even with nothing set: this is how peers
    /// learn our username without asking the relay who an account is. Re-sent
    /// at the same revision when the peer hasn't had our current access key.
    private func profileNeedsSending(to account: String) -> Bool {
        if readKVInt("pfsent:\(account)") < max(myProfileRevision, 1) { return true }
        // Also when they haven't had our current profile key (new, or changed
        // after a block).
        if readKVInt("pfpk:\(account)") != Self.accessKeyTag(myProfileKey) { return true }
        guard let accessKey = ownAccessKey() else { return false }
        return readKVInt("pfak:\(account)") != Self.accessKeyTag(accessKey)
    }

    /// Keychain item holding our sealed-sender access key (AppModel creates and
    /// publishes it).
    static let accessKeySecretName = "relay-access-key"

    /// Our access key, carried in profile updates so contacts can fetch our
    /// prekey bundles anonymously. Nil until AppModel has created it. Cached,
    /// since a group send checks it once per member.
    private func ownAccessKey() -> Data? {
        if let cachedOwnAccessKey { return cachedOwnAccessKey }
        guard let key = try? keychain.loadSecret(for: Self.accessKeySecretName), key.count == 32 else { return nil }
        cachedOwnAccessKey = key
        return key
    }
    @ObservationIgnored private var cachedOwnAccessKey: Data?
    /// The hourly contact-profile check (ProfileSync.swift).
    @ObservationIgnored var profileRefreshTask: Task<Void, Never>?
    /// Our account identity key pair, for signing our profile (ProfileSync.swift).
    func ownIdentityKeyPair() throws -> IdentityKeyPair { try keychain.identityKeyPair() }
    /// Set while a refused profile upload changes key, so it happens once.
    @ObservationIgnored var rotatingAfterRefusal = false

    /// Short tag recording which access key a peer last got. Not secret: kv is
    /// encrypted at rest, and it only has to tell a rotated key from the old one.
    private static func accessKeyTag(_ key: Data) -> Int64 {
        Int64(bitPattern: SHA256.hash(data: key).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
    }

    /// Uploads the avatar once per revision and caches the pointer.
    private func currentAvatarPointer() async throws -> Relay_Content_AttachmentPointer? {
        // Throws on a failed read, so the send waits rather than telling every
        // contact we removed our photo.
        guard let data = try readMyAvatar() else { return nil }
        let rev = myProfileRevision
        // The relay deletes attachments after 14 days, so an older upload is
        // made again rather than handed out dead.
        let uploadedAt = readKVInt("me:aptrat")
        if readKVInt("me:aptrrev") == rev, Int64(Date().timeIntervalSince1970) - uploadedAt < 12 * 86400,
           let cached = ((try? storage.database.query(
               "SELECT value FROM kv WHERE key = 'me:aptr'").first?.first?.data) ?? nil),
           let pointer = try? Relay_Content_AttachmentPointer(serializedBytes: cached) {
            return pointer
        }
        let sealed = try AttachmentCipher.seal(data)
        let id = try await api.uploadAttachment(sealed.ciphertext)
        var pointer = Relay_Content_AttachmentPointer()
        pointer.id = id
        pointer.key = sealed.key
        pointer.digest = sealed.digest
        pointer.contentType = "image/jpeg"
        pointer.size = UInt64(sealed.ciphertext.count)
        if let encoded = try? pointer.serializedData() {
            try? storage.database.run(
                "INSERT OR REPLACE INTO kv (key, value) VALUES ('me:aptr', ?)", [.blob(encoded)])
            writeKVInt("me:aptrrev", rev)
            writeKVInt("me:aptrat", Int64(Date().timeIntervalSince1970))
        }
        return pointer
    }

    /// Newest revision wins; a changed avatar is downloaded via the blob pipeline.
    func applyPeerProfile(_ profile: ProfileInfo) async {
        // Taken even when the rest of the profile is stale: peers re-send the
        // same revision to hand over a new access key.
        if let accessKey = profile.accessKey, profile.account != credentials.accountId,
           accessKey != knownAccessKey(profile.account) {
            rememberAccessKey(accessKey, for: profile.account)
        }
        if let profileKey = profile.profileKey, profile.account != credentials.accountId {
            rememberPeerProfileKey(profileKey, for: profile.account)
        }
        if profile.wantsProfile == true, profile.account != credentials.accountId {
            // They lost our profile (a restore); send it again even though we
            // sent this revision before.
            writeKVInt("pfsent:\(profile.account)", 0)
            Task { await sendMyProfileIfNeeded(toPeer: profile.account) }
        }
        let existing = (try? storage.messages.peerProfile(account: profile.account)) ?? nil
        if let existing, existing.revision >= profile.revision { return }

        var avatarData = existing?.avatarData
        var avatarId = existing?.avatarId
        var avatarReady = true
        if let avatar = profile.avatar {
            if avatar.id != existing?.avatarId {
                if let ciphertext = try? await api.downloadAttachment(id: avatar.id),
                   let opened = try? AttachmentCipher.open(ciphertext, key: avatar.key, digest: avatar.digest) {
                    let plaintext = SafeImage.avatarJPEG(from: opened)
                    // Under Communication Safety a flagged photo is never shown,
                    // so it isn't kept either.
                    let flagged = if let plaintext, SensitiveContent.isRestricted {
                        await SensitiveContent.isSensitive(imageData: plaintext)
                    } else { false }
                    avatarData = flagged ? nil : plaintext
                    avatarId = avatar.id
                } else {
                    // Don't advance the revision, so the next delivery retries.
                    avatarReady = false
                }
            }
        } else {
            avatarData = nil // peer cleared their photo
            avatarId = nil
        }
        // Keep the old revision on avatar failure so the next delivery retries.
        let revisionToStore = avatarReady ? profile.revision : (existing?.revision ?? 0)
        do {
            let linksJSON = Self.encodeLinks(
                profile.links.map { ProfileLink(label: $0.label, url: $0.url) })
            try storage.messages.upsertProfile(
                account: profile.account,
                displayName: profile.displayName.isEmpty ? nil : profile.displayName,
                avatarId: avatarId, avatarData: avatarData, revision: revisionToStore,
                status: profile.status.isEmpty ? nil : profile.status,
                bio: profile.bio.isEmpty ? nil : profile.bio,
                linksJSON: linksJSON.isEmpty ? nil : linksJSON,
                phone: profile.phone, email: profile.email
            )
        } catch {
            log.error("applyPeerProfile: upsertProfile failed: \(error)")
        }
        nameCache[profile.account] = nil
        avatarCache[profile.account] = nil
        refreshConversations()
        if let id = activeConversationId { refreshActiveMessages(ifShowing: id) }
    }

    /// A contact's profile fetched from the relay (ProfileSync.swift). Newest
    /// revision wins, as with pushed updates; the photo comes inline.
    func applyFetchedProfile(_ profile: Relay_Content_EncryptedProfile, account: String) async {
        let existing = (try? storage.messages.peerProfile(account: account)) ?? nil
        if let existing, existing.revision >= profile.timestamp, existing.avatarId != nil || profile.avatarJpeg.isEmpty {
            return
        }
        var avatarData: Data?
        var avatarId: String?
        if !profile.avatarJpeg.isEmpty {
            let id = "profile-" + SHA256.hash(data: profile.avatarJpeg).prefix(8).map { String(format: "%02x", $0) }.joined()
            if id == existing?.avatarId {
                avatarData = existing?.avatarData
            } else if let plaintext = SafeImage.avatarJPEG(from: profile.avatarJpeg) {
                // Under Communication Safety a flagged photo is never shown or kept.
                let flagged = SensitiveContent.isRestricted ? await SensitiveContent.isSensitive(imageData: plaintext) : false
                avatarData = flagged ? nil : plaintext
            }
            avatarId = id
        }
        let links = ProfileText.links(profile.links.map { ($0.label, $0.url) })
            .map { ProfileLink(label: $0.label, url: $0.url) }
        let linksJSON = Self.encodeLinks(links)
        let name = ProfileText.name(profile.displayName)
        let status = ProfileText.status(profile.status)
        let bio = ProfileText.bio(profile.bio)
        do {
            try storage.messages.upsertProfile(
                account: account,
                displayName: name.isEmpty ? nil : name,
                avatarId: avatarId, avatarData: avatarData,
                revision: max(profile.timestamp, existing?.revision ?? 0),
                status: status.isEmpty ? nil : status,
                bio: bio.isEmpty ? nil : bio,
                linksJSON: linksJSON.isEmpty ? nil : linksJSON,
                phone: ProfileText.phone(profile.phone), email: ProfileText.email(profile.email)
            )
        } catch {
            log.error("applyFetchedProfile: upsertProfile failed: \(error)")
            return
        }
        nameCache[account] = nil
        avatarCache[account] = nil
        refreshConversations()
        if let id = activeConversationId { refreshActiveMessages(ifShowing: id) }
    }

    func peerStatus(forAccount account: String) -> String {
        if account == credentials.accountId { return "" }
        return ((try? storage.messages.peerProfile(account: account)) ?? nil)?.status ?? ""
    }

    /// The phone number and email a contact shows on their profile.
    func peerPhone(forAccount account: String) -> String? {
        if account == credentials.accountId { return myProfilePhone.isEmpty ? nil : myProfilePhone }
        return ((try? storage.messages.peerProfile(account: account)) ?? nil)?.phone
    }

    func peerEmail(forAccount account: String) -> String? {
        if account == credentials.accountId { return myProfileEmail.isEmpty ? nil : myProfileEmail }
        return ((try? storage.messages.peerProfile(account: account)) ?? nil)?.email
    }

    func peerBio(forAccount account: String) -> String {
        if account == credentials.accountId { return myBio }
        return ((try? storage.messages.peerProfile(account: account)) ?? nil)?.bio ?? ""
    }

    func peerLinks(forAccount account: String) -> [ProfileLink] {
        if account == credentials.accountId { return myLinks }
        let json = ((try? storage.messages.peerProfile(account: account)) ?? nil)?.linksJSON
        return Self.decodeLinks(json)
    }

    func peerAvatarData(forAccount account: String) -> Data? {
        // Our own avatar is in kv, not the profiles table.
        if account == credentials.accountId { return myAvatarData }
        if avatarCache.keys.contains(account) { return avatarCache[account] ?? nil }
        // Their Relay profile photo first, then the photo in the user's Contacts.
        let profile: StoredProfile?
        do {
            profile = try storage.messages.peerProfile(account: account)
        } catch {
            // A failed read (the extension holding the database, say) isn't
            // "no photo": don't remember it, or the photo stays gone until
            // they change their profile.
            return contactLink(forAccount: account)?.thumbnail
        }
        let data = profile?.avatarData ?? contactLink(forAccount: account)?.thumbnail
        if avatarCache.count >= 200 { avatarCache.removeAll() }
        avatarCache[account] = data
        return data
    }

    func refreshCallHistory() {
        do {
            callHistory = try storage.messages.calls()
        } catch {
            log.error("refresh call history failed: \(error)")
        }
    }

    func clearCallHistory() {
        do {
            try storage.messages.clearCalls()
            callHistory = []
        } catch {
            log.error("clear call history failed: \(error)")
        }
    }

    func recordCall(_ call: StoredCall) {
        do {
            try storage.messages.upsertCall(call)
            refreshCallHistory()
            insertCallSystemMessage(call)
        } catch {
            log.error("record call failed: \(error)")
        }
    }

    private func insertCallSystemMessage(_ call: StoredCall) {
        guard let conversationId = existingConversation(withPeer: call.peerAccount) else { return }
        let kindWord = call.kind == .video ? "video" : "audio"
        let text: String
        switch (call.direction, call.outcome) {
        case (.incoming, .missed):
            text = "Missed \(kindWord) call"
        case (.incoming, .declined):
            text = "Declined \(kindWord) call"
        case (.outgoing, .missed), (.outgoing, .declined), (.outgoing, .failed):
            text = "Outgoing \(kindWord) call"
        default:
            if let connected = call.connectedAt, let ended = call.endedAt, ended > connected {
                let secs = Int((ended - connected) / 1000)
                let label = String(format: "%d:%02d", secs / 60, secs % 60)
                text = call.direction == .incoming
                    ? "Incoming \(kindWord) call · \(label)"
                    : "\(kindWord.capitalized) call · \(label)"
            } else {
                text = call.direction == .incoming ? "Incoming \(kindWord) call" : "\(kindWord.capitalized) call"
            }
        }
        // ChatView renders the "call:" prefix with a phone icon.
        let body = "call:\(text)"
        _ = try? storage.messages.insertMessage(
            id: UUID().uuidString,
            conversationId: conversationId,
            isOutgoing: false,
            body: body,
            timestamp: call.startedAt,
            status: .received,
            senderAccount: Self.systemSender
        )
        refreshConversations()
        refreshActiveMessages(ifShowing: conversationId)
    }

    /// The per-install secret that picks directory-lookup decoys, kept so a
    /// contact's decoys stay the same across launches (see DirectoryBuckets).
    private func loadDirectoryDecoySeed() {
        let key = "directory:decoySeed"
        if let seed = (try? storage.database.query("SELECT value FROM kv WHERE key = ?", [.text(key)]).first?.first?.data) ?? nil,
           seed.count == 32 {
            DirectoryBuckets.decoySeed = seed
            return
        }
        var seed = Data(count: 32)
        guard seed.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess
        else { return }
        try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)", [.text(key), .blob(seed)])
        DirectoryBuckets.decoySeed = seed
    }

    private static func groupAddedByKey(_ groupId: String) -> String { "group:addedBy:" + groupId }

    /// Who added us to a group that's still a message request.
    func groupRequestAdder(groupId: String) -> String? {
        let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(Self.groupAddedByKey(groupId))]
        ).first?.first?.data) ?? nil
        return data.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    func readKVInt(_ key: String) -> Int64 {
        guard let data = ((try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(key)]).first?.first?.data) ?? nil),
              let string = String(data: data, encoding: .utf8), let value = Int64(string)
        else { return 0 }
        return value
    }

    func writeKVInt(_ key: String, _ value: Int64) {
        try? storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
            [.text(key), .blob(Data(String(value).utf8))]
        )
    }

    private func cachedUsername(_ account: String) -> String? {
        (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text("un:\(account)")]
        ).first?.first?.data).flatMap { $0 }.flatMap { String(bytes: $0, encoding: .utf8) }
    }

    private func cacheUsername(_ account: String, _ username: String) {
        try? storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
            [.text("un:\(account)"), .blob(Data(username.utf8))]
        )
        // displayName may have cached the account-id fallback.
        nameCache[account] = nil
    }

    // MARK: - Draft persistence

    func readDraft(for conversationId: String) -> String {
        let key = "draft:\(conversationId)"
        return (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(key)]
        ).first?.first?.data).flatMap { $0 }.flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
    }

    func saveDraft(_ text: String, for conversationId: String) {
        let key = "draft:\(conversationId)"
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text(key)])
        } else {
            try? storage.database.run(
                "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                [.text(key), .blob(Data(text.utf8))]
            )
        }
    }

    // MARK: - Shared notepad

    func notepadContent(for conversationId: String) -> String {
        let key = "notepad:\(conversationId)"
        return (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(key)]
        ).first?.first?.data).flatMap { $0 }.flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
    }

    func setNotepadContent(_ content: String, for conversationId: String) {
        let key = "notepad:\(conversationId)"
        try? storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
            [.text(key), .blob(Data(content.utf8))]
        )
    }

    func sendNotepadUpdate(_ content: String, in conversationId: String) async {
        let body = notepadPrefix + content
        await sendMessage(body, in: conversationId)
        setNotepadContent(content, for: conversationId)
    }

    // MARK: - Scheduled messages

    struct ScheduledMessage: Codable, Identifiable {
        let id: String
        let conversationId: String
        let body: String
        let scheduledAt: Double  // Unix timestamp (seconds)
    }

    func scheduleMessage(_ body: String, in conversationId: String, at date: Date) {
        let msg = ScheduledMessage(
            id: UUID().uuidString,
            conversationId: conversationId,
            body: body,
            scheduledAt: date.timeIntervalSince1970
        )
        guard let data = try? JSONEncoder().encode(msg) else { return }
        try? storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
            [.text("sched:\(msg.id)"), .blob(data)]
        )
    }

    func scheduledMessages() -> [ScheduledMessage] {
        let rows = (try? storage.database.query(
            "SELECT value FROM kv WHERE key LIKE 'sched:%'"
        )) ?? []
        return rows.compactMap { row -> ScheduledMessage? in
            guard let data = row.first?.data else { return nil }
            return try? JSONDecoder().decode(ScheduledMessage.self, from: data)
        }.sorted { $0.scheduledAt < $1.scheduledAt }
    }

    func cancelScheduled(id: String) {
        try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text("sched:\(id)")])
    }

    func flushDueScheduledMessages() async {
        let now = Date().timeIntervalSince1970
        let due = scheduledMessages().filter { $0.scheduledAt <= now }
        for msg in due {
            cancelScheduled(id: msg.id)
            await sendMessage(msg.body, in: msg.conversationId)
        }
    }

    private func insertSystemLine(_ text: String, inGroup groupId: String) {
        guard let conversationId = (try? storage.messages.groupConversationId(groupId: groupId)) ?? nil else { return }
        insertSystemLine(text, conversationId: conversationId)
    }

    func insertSystemLine(_ text: String, conversationId: String) {
        _ = try? storage.messages.insertMessage(
            id: UUID().uuidString, conversationId: conversationId, isOutgoing: false,
            body: text, timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            status: .received, senderAccount: Self.systemSender
        )
        refreshConversations()
        refreshActiveMessages(ifShowing: conversationId)
    }

    func groupForConversation(_ conversationId: String) throws -> StoredGroup? {
        guard let groupId = try storage.database.query(
            "SELECT group_id FROM conversations WHERE id = ?", [.text(conversationId)]
        ).first?.first?.string else { return nil }
        return try storage.messages.group(id: groupId)
    }

    /// Legacy groups with no recorded admins are open to every member.
    private func requireGroupAdmin(_ group: StoredGroup) throws {
        guard Self.isGroupAdmin(credentials.accountId, in: group) else {
            throw GroupError.notAdmin
        }
    }

    /// An admin must be a current member. Legacy groups with no admin list
    /// treat every member, and only members, as admins.
    static func isGroupAdmin(_ account: String, in group: StoredGroup) -> Bool {
        guard group.members.contains(account) else { return false }
        return group.admins.isEmpty || group.admins.contains(account)
    }

    /// Groups are entirely client-side; the relay never learns a group exists,
    /// its name or its members. Returns the conversation id.
    func createGroup(name: String, memberUsernames: [String]) async throws -> String {
        var members: [String] = [credentials.accountId]
        for username in memberUsernames {
            let account = try await resolveAccount(username: username)
            if !members.contains(account) { members.append(account) }
            try? await refreshSessions(withPeer: account) // pairwise sessions for SKDM/control
        }
        let groupId = UUID().uuidString
        let distributionId = UUID().uuidString
        try storage.messages.upsertGroup(
            id: groupId, name: name, distributionId: distributionId, revision: 1,
            members: members, admins: [credentials.accountId]
        )
        refreshConversations()
        if let stored = try storage.messages.group(id: groupId) {
            try? await distributeSenderKeyIfNeeded(group: stored)
            await sendGroupUpdate(.create, group: stored, target: "")
        }
        insertSystemLine("You created \"\(name)\"", inGroup: groupId)
        if let stored = try storage.messages.group(id: groupId) {
            await distributeProfileToGroupMembersIfNeeded(group: stored)
        }
        return try storage.messages.groupConversationId(groupId: groupId) ?? ""
    }

    func addGroupMember(username: String, toGroup groupId: String) async throws {
        let account = try await resolveAccount(username: username)
        try? await refreshSessions(withPeer: account)
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(existing)
        var members = existing.members
        if !members.contains(account) { members.append(account) }
        try storage.messages.upsertGroup(
            id: groupId, name: existing.name, distributionId: existing.distributionId,
            revision: existing.revision + 1, members: members, admins: existing.admins,
            isAnnounceOnly: existing.isAnnounceOnly
        )
        refreshConversations()
        if let stored = try storage.messages.group(id: groupId) {
            try? await distributeSenderKeyIfNeeded(group: stored)
            await sendGroupUpdate(.add, group: stored, target: account)
        }
        insertSystemLine("You added \(username)", inGroup: groupId)
    }

    func removeGroupMember(_ account: String, fromGroup groupId: String) async throws {
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(existing)
        let members = existing.members.filter { $0 != account }
        // Rotate the sender-key epoch so the removed member can't read future
        // messages: a new distribution id makes every member mint a new key.
        let newDistributionId = UUID().uuidString
        try storage.messages.upsertGroup(
            id: groupId, name: existing.name, distributionId: newDistributionId,
            revision: existing.revision + 1, members: members,
            admins: existing.admins.filter { $0 != account }, isAnnounceOnly: existing.isAnnounceOnly
        )
        // The removed member knows the invite capability; replace it so they
        // can't rejoin.
        if groupInviteKey(groupId) != nil {
            setGroupInviteKey(groupId, Self.randomInviteKey())
        }
        refreshConversations()
        if let stored = try storage.messages.group(id: groupId) {
            try? await distributeSenderKeyIfNeeded(group: stored)
            await sendGroupUpdate(.remove, group: stored, target: account)
            // Tell the removed member too, without the new invite key.
            var notice = Relay_Content_GroupUpdate()
            notice.action = .remove
            notice.target = account
            await sendGroupUpdateCustom(notice, group: stored, to: [account], includeInviteKey: false)
        }
        insertSystemLine("You removed \(displayName(forAccount: account))", inGroup: groupId)
    }

    func renameGroup(groupId: String, name: String) async throws {
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(existing)
        try storage.messages.upsertGroup(
            id: groupId, name: name, distributionId: existing.distributionId,
            revision: existing.revision + 1, members: existing.members,
            admins: existing.admins, isAnnounceOnly: existing.isAnnounceOnly
        )
        refreshConversations()
        if let stored = try storage.messages.group(id: groupId) {
            var update = Relay_Content_GroupUpdate()
            update.action = .rename
            update.name = name
            await sendGroupUpdateCustom(update, group: stored)
        }
        insertSystemLine("You renamed the group to \"\(name)\"", inGroup: groupId)
    }

    func setGroupDescription(_ description: String, groupId: String) async throws {
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(existing)
        try storage.messages.setGroupDescription(id: groupId, description: description)
        refreshConversations()
        if let stored = try storage.messages.group(id: groupId) {
            var update = Relay_Content_GroupUpdate()
            update.action = .describe
            update.description_p = description
            await sendGroupUpdateCustom(update, group: stored)
        }
        insertSystemLine("You updated the group description", inGroup: groupId)
    }

    func setGroupAvatar(_ data: Data, groupId: String) async throws {
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(existing)
        // Same encrypted-attachment path as media.
        let sealed = try AttachmentCipher.seal(data)
        let blobId = try await api.uploadAttachment(sealed.ciphertext)
        try storage.messages.setGroupAvatar(id: groupId, avatarData: data)
        refreshConversations()
        if let stored = try storage.messages.group(id: groupId) {
            var update = Relay_Content_GroupUpdate()
            update.action = .avatar
            var ptr = Relay_Content_AttachmentPointer()
            ptr.id = blobId
            ptr.key = sealed.key
            ptr.digest = sealed.digest
            ptr.contentType = "image/jpeg"
            update.avatar = ptr
            await sendGroupUpdateCustom(update, group: stored)
        }
    }

    /// The relay stores only ciphertext; the key is in the URL fragment. The
    /// embedded invite capability lets members verify a joiner held the link.
    func createGroupInviteLink(groupId: String) async throws -> String {
        guard let group = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(group)
        // First link: create the invite capability and silently share it with members.
        if groupInviteKey(groupId) == nil {
            setGroupInviteKey(groupId, Self.randomInviteKey())
            var announce = Relay_Content_GroupUpdate()
            announce.action = .unspecified // silent; carries only the invite key
            await sendGroupUpdateCustom(announce, group: group)
        }
        guard let inviteKey = groupInviteKey(groupId) else { throw GroupError.notFound }
        let payload = GroupInvitePayload(
            groupId: groupId, name: group.name, members: group.members,
            distributionId: group.distributionId, inviteKey: inviteKey, admins: group.admins,
            revision: group.revision
        )
        let sealed = try AttachmentCipher.seal(try JSONEncoder().encode(payload))
        let (token, _) = try await api.createEncryptedGroupInvite(blob: sealed.ciphertext)
        let fragment = (sealed.key + sealed.digest).base64URLEncodedString()
        return "https://relaymsg.app/g/\(token)#\(fragment)"
    }

    /// Stops every invite link made so far from working: members only accept
    /// a self-join that carries the current capability, which this replaces.
    func resetGroupInviteLink(groupId: String) async throws {
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(existing)
        // A new revision, so members ahead of our last one don't drop it as stale.
        try storage.messages.upsertGroup(
            id: groupId, name: existing.name, distributionId: existing.distributionId,
            revision: existing.revision + 1, members: existing.members,
            admins: existing.admins, isAnnounceOnly: existing.isAnnounceOnly
        )
        guard let group = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        setGroupInviteKey(groupId, Self.randomInviteKey())
        var announce = Relay_Content_GroupUpdate()
        announce.action = .unspecified // silent; carries only the invite key
        await sendGroupUpdateCustom(announce, group: group)
        insertSystemLine("You reset the group's invite link", inGroup: groupId)
    }

    // MARK: - Device linking

    enum LinkingError: LocalizedError {
        case serverMismatch
        case notAuthorized
        var errorDescription: String? {
            switch self {
            case .serverMismatch:
                return "That device is connected to a different Relay server. Point both devices at the same server and try again."
            case .notAuthorized:
                return "Linking was cancelled — biometric confirmation is required to add a device."
            }
        }
    }

    /// Primary side of linking: registers the new device, then seals the shared
    /// identity key and its credentials to the device's ephemeral key. The
    /// identity private key must never be logged.
    func provisionScannedDevice(
        sessionId: String,
        ephemeralPublicKey: Data,
        newDeviceServerURL: String,
        deviceName: String?,
        syncConversations: Bool,
        syncHistory: Bool
    ) async throws {
        // The new device polls the relay it created the session on.
        guard newDeviceServerURL == serverURL.absoluteString else {
            throw LinkingError.serverMismatch
        }
        // Linking shares the account identity, so require user presence.
        guard await BiometricGate.authenticate(reason: "Confirm linking a new device to your Relay account.", requirePasscode: true) else {
            throw LinkingError.notAuthorized
        }
        let password = Self.newDevicePassword()
        let authorization = try await deviceMutationAuthorization(action: "link", targetDeviceId: 0, password: password)
        // The relay stores no device names.
        let deviceId = try await api.linkDevice(password: password, deviceName: nil, authorization: authorization)

        // Until the payload is stored the new device can never sign in, so a
        // failure from here on removes it rather than leaving a keyless row.
        do {
            // Every device of the account presents the same identity.
            let identityData = try keychain.identityKeyPair().serialize()

            var peers: [LinkProvisioningPayload.PeerStub] = []
            let convList = conversations.filter { $0.groupId == nil && !$0.peerAccount.isEmpty }
            var historyId: String?
            var historyKey: Data?
            var historyDigest: Data?
            // With the encrypted chat list and history backup, the new device
            // restores everything from them: bring both up to date first.
            let chatListKey = chatListKeyForLinking
            if chatListKey != nil {
                await uploadAccountStorage()
                await backUpHistoryIfDue(force: true)
            } else if syncConversations {
                peers = convList.prefix(50).map { .init(account: $0.peerAccount, username: $0.peerUsername) }
            }
            if chatListKey == nil, syncHistory {
                if let (id, key, digest) = try? await buildAndUploadHistory(conversations: convList) {
                    historyId = id
                    historyKey = key
                    historyDigest = digest
                }
            }

            // Sign a transcript binding the session, the ephemeral key and the
            // credentials, so the new device can reject a replayed or swapped blob.
            let signature = try ProvisioningSignature.sign(
                sessionId: sessionId,
                recipientEphemeralPublicKey: ephemeralPublicKey,
                accountId: credentials.accountId,
                deviceId: deviceId,
                password: password,
                identityKeyPair: identityData
            )
            let payload = LinkProvisioningPayload(
                identityKeyPair: identityData,
                accountId: credentials.accountId,
                username: username,
                deviceId: deviceId,
                password: password,
                serverURL: serverURL.absoluteString,
                peers: peers,
                historyId: historyId,
                historyKey: historyKey,
                historyDigest: historyDigest,
                chatListKey: chatListKey,
                signature: signature
            )
            let plaintext = try JSONEncoder().encode(payload)
            let blob = try ProvisioningCipher.seal(plaintext, toEphemeralPublicKey: ephemeralPublicKey)
            try await api.storeProvisioningBlob(sessionId: sessionId, blob: blob)
        } catch {
            await removeUnprovisionedDevice(deviceId)
            throw error
        }

        // The next sync copy fetches the device list again, so it reaches the new device.
        ownDevicesRefreshedAt = nil

        // Record the link in the Relay chat so it can't happen silently.
        postRelayNotice("A new device (device \(deviceId)) was linked to your account. \(Self.untrustedDeviceAdvice)")
    }

    /// Best effort: the relay also reaps devices that never publish keys.
    private func removeUnprovisionedDevice(_ deviceId: UInt32) async {
        do {
            let authorization = try await deviceMutationAuthorization(action: "remove", targetDeviceId: deviceId, password: "")
            try await api.removeDevice(deviceId: deviceId, authorization: authorization)
        } catch {
            log.warning("link: removing the unprovisioned device failed: \(error)")
        }
    }

    /// 32 random bytes, URL-safe base64.
    static func newDevicePassword() -> String {
        var b = Data(count: 32)
        let status = b.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return b.base64URLEncodedString()
    }

    private func buildAndUploadHistory(conversations convList: [Conversation]) async throws -> (String, Data, Data)? {
        var historyEntries: [[String: Any]] = []
        var totalMessages = 0
        for conv in convList.prefix(20) {
            guard !conv.peerAccount.isEmpty,
                  let msgs = try? storage.messages.messages(in: conv.id, limit: 50),
                  !msgs.isEmpty else { continue }
            totalMessages += msgs.count
            if totalMessages > 500 { break }
            let msgArray: [[String: Any]] = msgs.map { m in
                var d: [String: Any] = [
                    "id": m.id,
                    "body": m.body,
                    "timestamp": m.timestamp,
                    "isOutgoing": m.isOutgoing,
                    "status": m.status.rawValue
                ]
                if let r = m.replyTo {
                    d["replyTimestamp"] = r.targetTimestamp
                    d["replyAuthor"] = r.author
                    d["replyText"] = r.text
                }
                return d
            }
            var entry: [String: Any] = ["peer": conv.peerAccount, "messages": msgArray]
            if let u = conv.peerUsername { entry["username"] = u }
            historyEntries.append(entry)
        }
        guard !historyEntries.isEmpty else { return nil }
        let json = try JSONSerialization.data(withJSONObject: historyEntries)
        let sealed = try AttachmentCipher.seal(json)
        let attachmentId = try await api.uploadAttachment(sealed.ciphertext)
        return (attachmentId, sealed.key, sealed.digest)
    }

    /// Imports the history blob the primary uploaded during linking.
    func importHistoryBlob(attachmentId: String, key: Data, digest: Data) async {
        guard let ciphertext = try? await api.downloadAttachment(id: attachmentId) else { return }
        guard let plaintext = try? AttachmentCipher.open(ciphertext, key: key, digest: digest) else { return }
        guard let entries = (try? JSONSerialization.jsonObject(with: plaintext)) as? [[String: Any]] else { return }
        for entry in entries {
            guard let peer = entry["peer"] as? String, !peer.isEmpty else { continue }
            let username = entry["username"] as? String
            let convId = (try? storage.messages.conversation(withPeer: peer, username: username)) ?? ""
            guard !convId.isEmpty else { continue }
            let msgs = entry["messages"] as? [[String: Any]] ?? []
            for m in msgs {
                guard let id = m["id"] as? String,
                      let body = m["body"] as? String,
                      let timestamp = m["timestamp"] as? Int64,
                      let isOutgoing = m["isOutgoing"] as? Bool else { continue }
                let statusStr = m["status"] as? String ?? "received"
                let status = MessageStatus(rawValue: statusStr) ?? .received
                let replyTo: QuotedMessage? = (m["replyTimestamp"] as? Int64).map {
                    QuotedMessage(targetTimestamp: $0, author: m["replyAuthor"] as? String ?? "", text: m["replyText"] as? String ?? "")
                }
                _ = try? storage.messages.insertMessage(
                    id: id, conversationId: convId, isOutgoing: isOutgoing,
                    body: body, timestamp: timestamp, status: status, replyTo: replyTo
                )
            }
            // History is pre-read; don't show imported messages as unread.
            try? storage.messages.markConversationRead(convId)
        }
        refreshConversations()
    }

    // MARK: - Backup snapshot

    /// Local chat state; HistoryBackup and the chat-list blob encrypt it before it leaves the device.
    struct BackupSnapshot: Codable {
        struct Message: Codable {
            let id: String
            let body: String
            let timestamp: Int64
            let isOutgoing: Bool
            let status: String
            let senderAccount: String?
            let replyTimestamp: Int64?
            let replyAuthor: String?
            let replyText: String?
            /// Photos and files in the history backup (Relay Supporter).
            var attachments: [Attachment]? = nil
        }
        /// An attachment's cached ciphertext, stored in the history backup as
        /// segments `index` (see HistoryBackup.swift).
        struct Attachment: Codable {
            let index: Int64
            let parts: Int
            let key: Data
            let digest: Data
            let contentType: String
            let size: Int64
            let filename: String?
            let width: Int
            let height: Int
        }
        struct Conversation: Codable {
            let peerAccount: String
            let username: String?
            let groupId: String?
            let messages: [Message]
            /// Nil in older backups (treated as accepted).
            var accepted: Bool?
            var disappearingSeconds: Int64?
            var mediaRequiresBiometric: Bool?
            var requireBiometricChat: Bool?
            var hidePreviews: Bool?
        }
        struct Group: Codable {
            let id: String
            let name: String
            let distributionId: String
            let revision: Int64
            let members: [String]
            let admins: [String]
            let isAnnounceOnly: Bool
        }
        var version: Int = 1
        var conversations: [Conversation]
        var groups: [Group]
        /// Contacts' profile keys and ours (ProfileSync.swift), in the chat
        /// list only. Nil in older backups.
        var profileKeys: [String: Data]? = nil
        var myProfileKey: Data? = nil
        var myProfileKeyAt: Int64? = nil
        /// The write secret for `myProfileKey`; only our own devices get it.
        var myProfileWrite: Data? = nil
    }

    /// Leaves out what the user expects not to outlive this device: chats
    /// hidden by Panic Mode, disappearing messages and view-once media.
    func exportBackupSnapshot() -> BackupSnapshot {
        var convs: [BackupSnapshot.Conversation] = []
        var groups: [BackupSnapshot.Group] = []
        let hidden = PanicModeManager.hiddenConversationIdsSnapshot()
        for conv in (try? storage.messages.conversations()) ?? [] where !hidden.contains(conv.id) {
            let expiring = Set(((try? storage.database.query(
                "SELECT id FROM messages WHERE conversation_id = ? AND expires_at IS NOT NULL", [.text(conv.id)]
            )) ?? []).compactMap { $0.first?.string })
            let kept = ((try? storage.messages.messages(in: conv.id, limit: 100_000)) ?? []).filter {
                !expiring.contains($0.id) && !$0.body.hasPrefix("~once~") && !$0.isDeleted
            }
            let msgs = kept.map { m in
                BackupSnapshot.Message(
                    id: m.id, body: m.body, timestamp: m.timestamp,
                    isOutgoing: m.isOutgoing, status: m.status.rawValue, senderAccount: m.senderAccount,
                    replyTimestamp: m.replyTo?.targetTimestamp,
                    replyAuthor: m.replyTo?.author, replyText: m.replyTo?.text
                )
            }
            convs.append(BackupSnapshot.Conversation(
                peerAccount: conv.peerAccount, username: conv.peerUsername,
                groupId: conv.groupId, messages: msgs,
                accepted: conv.accepted, disappearingSeconds: conv.disappearingSeconds,
                mediaRequiresBiometric: conv.mediaRequiresBiometric,
                requireBiometricChat: conv.requireBiometricChat, hidePreviews: conv.hidePreviews
            ))
            if let gid = conv.groupId, let g = try? storage.messages.group(id: gid) {
                groups.append(BackupSnapshot.Group(
                    id: g.id, name: g.name, distributionId: g.distributionId, revision: g.revision,
                    members: g.members, admins: g.admins, isAnnounceOnly: g.isAnnounceOnly
                ))
            }
        }
        return BackupSnapshot(conversations: convs, groups: groups)
    }

    /// Idempotent: existing message ids are skipped.
    func importBackupSnapshot(_ snapshot: BackupSnapshot) {
        // A snapshot only adds groups or moves them forward. The relay can serve
        // an old one, and an older roster could re-add a removed member and
        // hand them the next sender key.
        for g in snapshot.groups {
            try? storage.messages.upsertGroup(
                id: g.id, name: g.name, distributionId: g.distributionId, revision: g.revision,
                members: g.members, admins: g.admins, isAnnounceOnly: g.isAnnounceOnly, onlyIfNewer: true
            )
        }
        for c in snapshot.conversations {
            let convId: String
            if let gid = c.groupId {
                // The group was upserted above; never create it via the
                // 1:1-only conversation(withPeer:).
                convId = ((try? storage.messages.groupConversationId(groupId: gid)) ?? nil) ?? ""
            } else {
                convId = (try? storage.messages.conversation(
                    withPeer: c.peerAccount, username: c.username, accepted: c.accepted ?? true)) ?? ""
            }
            guard !convId.isEmpty else { continue }
            // The restored chat keeps its request state and locks.
            if c.accepted == false { try? storage.messages.setConversationAccepted(convId, accepted: false) }
            if c.mediaRequiresBiometric != nil || c.requireBiometricChat != nil || c.hidePreviews != nil {
                try? storage.messages.setConversationPrivacy(
                    convId,
                    mediaRequiresBiometric: c.mediaRequiresBiometric ?? false,
                    requireBiometricChat: c.requireBiometricChat ?? false,
                    hidePreviews: c.hidePreviews ?? false
                )
            }
            for m in c.messages {
                let replyTo = m.replyTimestamp.map {
                    QuotedMessage(targetTimestamp: $0, author: m.replyAuthor ?? "", text: m.replyText ?? "")
                }
                // Backed-up attachments download from the backup when opened.
                let attachments = (m.attachments ?? []).map { a in
                    StoredAttachment(
                        id: Self.historyAttachmentId(index: a.index, parts: a.parts), key: a.key, digest: a.digest,
                        contentType: a.contentType, size: a.size, filename: a.filename,
                        width: a.width, height: a.height, isDownloaded: false)
                }
                _ = try? storage.messages.insertMessage(
                    id: m.id, conversationId: convId, isOutgoing: m.isOutgoing,
                    body: m.body, timestamp: m.timestamp,
                    status: MessageStatus(rawValue: m.status) ?? .received,
                    replyTo: replyTo, attachments: attachments, senderAccount: m.senderAccount
                )
            }
            // After the inserts: restored messages predate the timer and must
            // not start expiring now.
            if let secs = c.disappearingSeconds, secs > 0 {
                try? storage.messages.setDisappearingSeconds(convId, seconds: secs)
            }
            try? storage.messages.markConversationRead(convId)
        }
        refreshConversations()
    }

    /// Empty conversations for a newly linked device's synced chat list.
    func importConversationStubs(_ peers: [(account: String, username: String?)]) {
        for (account, uname) in peers {
            guard !account.isEmpty else { continue }
            _ = try? storage.messages.conversation(withPeer: account, username: uname)
        }
        refreshConversations()
    }

    func listLinkedDevices() async throws -> [RelayKit.LinkedDevice] {
        try await api.listDevices()
    }

    // MARK: - Remote wipe

    /// Every device on the account wipes itself on receipt.
    func sendNukeCommand() async throws {
        try await Self.sendNukeCommand(api: api, keychain: keychain, credentials: credentials)
    }

    /// The same without a running service: the distress PIN sends it while the
    /// database is locked. Needs only the Keychain (identity and device keys).
    static func sendNukeCommand(api: RelayAPIClient, keychain: KeychainSecureStore,
                                credentials: RelayCredentials) async throws {
        let creationTimeMs = Int64(Date().timeIntervalSince1970 * 1000)
        let initiatingDeviceId = credentials.deviceId
        // The device auth key is registered through the relay, so it proves
        // nothing to our other devices. They trust only the account identity
        // key's signature, carried in the command id ("<uuid>.<base64url sig>"),
        // which the relay passes through verbatim.
        let nonce = UUID().uuidString
        let identityPayload = Data(nukeIdentityPayload(
            accountId: credentials.accountId, nonce: nonce,
            creationTimeMs: creationTimeMs, initiatingDeviceId: initiatingDeviceId
        ).utf8)
        let identitySignature = Data(try keychain.identityKeyPair().privateKey.generateSignature(message: identityPayload))
        let commandId = "\(nonce).\(identitySignature.base64URLEncodedString())"
        let payload = nukeCanonicalPayload(
            accountId: credentials.accountId,
            commandId: commandId,
            creationTimeMs: creationTimeMs,
            initiatingDeviceId: initiatingDeviceId
        )
        let publicKey = try keychain.deviceAuthorizationPublicKey()
        try await api.setDeviceAuthorizationKey(publicKey)
        let signature = try keychain.signDeviceAuthorizationPayload(Data(payload.utf8))
        try await api.sendNukeCommand(
            commandId: commandId,
            creationTimeMs: creationTimeMs,
            initiatingDeviceId: initiatingDeviceId,
            signature: signature
        )
    }

    private func handleNukeEvent(_ nuke: NukeEvent) async {
        guard nuke.accountId == credentials.accountId else {
            log.warning("nuke: received command for wrong account, ignoring")
            return
        }
        // Reject commands older than 5 minutes.
        let age = Int64(Date().timeIntervalSince1970 * 1000).subtractingReportingOverflow(nuke.creationTimeMs)
        let ageMs = age.partialValue
        guard !age.overflow, ageMs >= -30_000 && ageMs <= 5 * 60 * 1000 else {
            log.warning("nuke: command timestamp out of acceptable range, ignoring")
            return
        }
        // Only our own devices hold the identity private key; the relay doesn't.
        let parts = nuke.commandId.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let signature = Data(base64URLEncoded: parts[1]),
              engine.verifyOwnIdentitySignature(signature, message: Data(Self.nukeIdentityPayload(
                  accountId: nuke.accountId, nonce: parts[0],
                  creationTimeMs: nuke.creationTimeMs, initiatingDeviceId: nuke.initiatingDeviceId
              ).utf8))
        else {
            log.warning("nuke: identity signature missing or invalid, ignoring")
            return
        }
        log.info("nuke: verified command from device \(nuke.initiatingDeviceId), executing wipe")
        await onNukeReceived?()
    }

    private func refreshDeviceList() async throws {
        _ = try await api.listDevices()
        // A device was added or removed; the next sync must re-fetch the device list.
        resetSession(withPeer: credentials.accountId)
    }

    private static func nukeIdentityPayload(accountId: String, nonce: String, creationTimeMs: Int64, initiatingDeviceId: UInt32) -> String {
        ["relay-nuke-identity-v1", accountId, nonce, String(creationTimeMs), String(initiatingDeviceId)].joined(separator: "\n")
    }

    private static func nukeCanonicalPayload(accountId: String, commandId: String, creationTimeMs: Int64, initiatingDeviceId: UInt32) -> String {
        ["relay-nuke-v1", accountId, commandId, String(creationTimeMs), String(initiatingDeviceId)].joined(separator: "\n")
    }

    /// First step of signing out, so no ghost device keeps collecting messages.
    func removeThisDeviceFromServer() async throws {
        isRemovingSelf = true
        let authorization = try await deviceMutationAuthorization(
            action: "remove", targetDeviceId: credentials.deviceId, password: "")
        try await api.removeDevice(deviceId: credentials.deviceId, authorization: authorization)
    }

    // MARK: - Device labels

    /// This device's stored label, or a model-only one.
    var myDeviceLabel: DeviceLabel {
        deviceLabel(forDevice: credentials.deviceId)
            ?? DeviceLabel(model: DeviceModel.current, region: "", updatedAt: 0)
    }

    /// Labels are shared sealed between our own devices; the relay never sees them.
    func deviceLabel(forDevice deviceId: UInt32) -> DeviceLabel? {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text("devinfo:\(deviceId)")]
        ))?.first?.first?.data else { return nil }
        return try? JSONDecoder().decode(DeviceLabel.self, from: data)
    }

    /// Shares this device's label (model and approximate region) with our other
    /// devices. Without `force`, only when changed or over a day old.
    func publishDeviceLabel(force: Bool) async {
        let previous = deviceLabel(forDevice: credentials.deviceId)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // Check freshness before taking a location fix: the geocoder is
        // Apple's, so don't send it coordinates on every launch.
        if !force, let previous, now - previous.updatedAt < 86_400_000,
           previous.model == DeviceModel.current {
            return
        }
        let setting = regionSetting
        let region = setting.on ? await DeviceRegion.shared.currentRegion() : ""
        var label = DeviceLabel(model: DeviceModel.current, region: region, updatedAt: now)
        // Keep the last known region unless regions were turned off.
        if label.region.isEmpty, setting.on, let previous { label.region = previous.region }
        let unchanged = previous.map { $0.model == label.model && $0.region == label.region } ?? false
        let fresh = previous.map { now - $0.updatedAt < 86_400_000 } ?? false
        if unchanged && fresh && !force { return }
        if let data = try? JSONEncoder().encode(label) {
            try? storage.database.run(
                "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                [.text("devinfo:\(credentials.deviceId)"), .blob(data)])
        }
        var content = Relay_Content_Content()
        content.deviceInfo.model = label.model
        content.deviceInfo.region = label.region
        content.deviceInfo.updatedAt = label.updatedAt
        content.deviceInfo.showRegions = setting.on
        content.deviceInfo.showRegionsAt = setting.at
        await sendSyncToOwnDevices(content: content, peer: "", timestamp: now)
    }

    /// The account-wide "show device regions" choice, shared with our other
    /// devices inside the label (kv `devinfo-regions`, written by
    /// EnvelopeProcessor too). Newest change wins.
    struct RegionSetting: Codable {
        var on: Bool
        var at: Int64
    }

    private static let regionSettingKV = "devinfo-regions"
    private static let legacyRegionEnabledKey = "relay.deviceRegion.enabled"

    var regionSetting: RegionSetting {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(Self.regionSettingKV)]
        ))?.first?.first?.data,
              let setting = try? JSONDecoder().decode(RegionSetting.self, from: data)
        else { return RegionSetting(on: false, at: 0) }
        return setting
    }

    private func storeRegionSetting(_ setting: RegionSetting) {
        guard let data = try? JSONEncoder().encode(setting) else { return }
        try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                  [.text(Self.regionSettingKV), .blob(data)])
    }

    /// Turns regions on or off on every device of this account. Turning them
    /// off asks for the second step, so a device someone else linked can't
    /// hide where it is. False if that was cancelled.
    @discardableResult
    func setShowsDeviceRegions(_ on: Bool) async -> Bool {
        if !on, !(await StepUpCoordinator.shared.confirm()) { return false }
        storeRegionSetting(RegionSetting(on: on, at: Int64(Date().timeIntervalSince1970 * 1000)))
        if on { DeviceRegion.shared.requestAccessIfNeeded() }
        await publishDeviceLabel(force: true)
        return true
    }

    /// Brings this device's label in line with the account's region choice,
    /// which another device may have changed.
    private func followRegionSetting() async {
        // Builds before the setting was account-wide kept it per device.
        if UserDefaults.standard.object(forKey: Self.legacyRegionEnabledKey) != nil {
            if regionSetting.at == 0, UserDefaults.standard.bool(forKey: Self.legacyRegionEnabledKey) {
                storeRegionSetting(RegionSetting(on: true, at: Int64(Date().timeIntervalSince1970 * 1000)))
                UserDefaults.standard.removeObject(forKey: Self.legacyRegionEnabledKey)
                await publishDeviceLabel(force: true)
                return
            }
            UserDefaults.standard.removeObject(forKey: Self.legacyRegionEnabledKey)
        }
        let on = regionSetting.on
        let shown = !myDeviceLabel.region.isEmpty
        if on, !shown {
            // The prompt only shows while the app is open; otherwise the next launch asks.
            if UIApplication.shared.applicationState == .active { DeviceRegion.shared.requestAccessIfNeeded() }
            if DeviceRegion.shared.isAuthorized { await publishDeviceLabel(force: true) }
        } else if !on, shown {
            await publishDeviceLabel(force: true)
        }
    }

    /// After our own devices' labels arrive: follow their region choice and
    /// introduce ourselves to any we haven't yet.
    func handleOwnDeviceLabels() async {
        await followRegionSetting()
        await introduceToLabelledDevices()
    }

    /// Sends our label to own devices we've heard from but never sent it to.
    /// A device's own label arriving shows it can now receive; ours, sent the
    /// moment it was linked, usually reached it before it could.
    private func introduceToLabelledDevices() async {
        let rows = (try? storage.database.query("SELECT key FROM kv WHERE key LIKE 'devinfo:%'", [])) ?? []
        let labelled = Set(rows.compactMap { $0.first?.string.flatMap { UInt32($0.dropFirst("devinfo:".count)) } })
            .subtracting([credentials.deviceId])
        let introducedKey = "devinfo-introduced"
        let stored = (try? storage.database.query("SELECT value FROM kv WHERE key = ?", [.text(introducedKey)]))?
            .first?.first?.data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let introduced = Set(stored.split(separator: ",").compactMap { UInt32($0) })
        guard !labelled.isSubset(of: introduced) else { return }
        await publishDeviceLabel(force: true)
        let updated = labelled.union(introduced).sorted().map(String.init).joined(separator: ",")
        try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                  [.text(introducedKey), .blob(Data(updated.utf8))])
    }

    func removeLinkedDevice(deviceId: UInt32) async throws {
        let authorization = try await deviceMutationAuthorization(action: "remove", targetDeviceId: deviceId, password: "")
        try await api.removeDevice(deviceId: deviceId, authorization: authorization)
        postRelayNotice("Device \(deviceId) was unlinked from your account. It no longer gets new messages, but it still holds your account's security key; if someone else may have it, sign in to your account again on this iPhone to make a new one.")
    }

    private func deviceMutationAuthorization(action: String, targetDeviceId: UInt32, password: String) async throws -> RelayKit.DeviceMutationAuthorization {
        let publicKey = try keychain.deviceAuthorizationPublicKey()
        try await api.setDeviceAuthorizationKey(publicKey)
        let list = try await api.deviceList()
        let version = list.deviceListVersion
        let payload = [
            "relay-device-list-v1",
            credentials.accountId,
            String(version),
            action,
            String(targetDeviceId),
            password
        ].joined(separator: "\n")
        let signature = try keychain.signDeviceAuthorizationPayload(Data(payload.utf8))
        return RelayKit.DeviceMutationAuthorization(
            expectedVersion: version,
            signerDeviceId: credentials.deviceId,
            signature: signature.base64EncodedString()
        )
    }

    /// Decrypts an invite for preview; stores nothing and contacts no member.
    /// `fragment` is the base64url key||digest from the link's fragment.
    func previewGroupInvite(token: String, fragment: String) async throws -> GroupInvitePreview {
        guard let keyDigest = Data(base64URLEncoded: fragment), keyDigest.count == 64 else {
            throw RelayAPIError.malformedResponse
        }
        let blob = try await api.claimEncryptedGroupInvite(token: token)
        let json = try AttachmentCipher.open(
            blob, key: Data(keyDigest.prefix(32)), digest: Data(keyDigest.suffix(32))
        )
        let payload = try JSONDecoder().decode(GroupInvitePayload.self, from: json)
        guard Self.isValidGroupId(payload.groupId, ownAccount: credentials.accountId) else {
            throw GroupError.notFound
        }
        var preview = GroupInvitePreview(groupName: ProfileText.groupName(payload.name), memberCount: payload.members.count, payload: json)
        if let existing = try storage.messages.group(id: payload.groupId),
           existing.members.contains(credentials.accountId) {
            preview.existingConversationId = try storage.messages.groupConversationId(groupId: payload.groupId)
        }
        return preview
    }

    /// Announces the join with the invite capability echoed, so a non-admin
    /// self-add is accepted.
    func acceptGroupInvite(_ preview: GroupInvitePreview) async throws -> String {
        let payload = try JSONDecoder().decode(GroupInvitePayload.self, from: preview.payload)
        guard Self.isValidGroupId(payload.groupId, ownAccount: credentials.accountId) else {
            throw GroupError.notFound
        }
        // Already a member: the invite's snapshot is older than our state and
        // could restore members removed since the link was made.
        if let existing = try storage.messages.group(id: payload.groupId),
           existing.members.contains(credentials.accountId) {
            return try storage.messages.groupConversationId(groupId: payload.groupId) ?? ""
        }

        var members = payload.members
        if !members.contains(credentials.accountId) { members.append(credentials.accountId) }
        setGroupInviteKey(payload.groupId, payload.inviteKey)
        try storage.messages.upsertGroup(
            id: payload.groupId, name: payload.name, distributionId: payload.distributionId,
            revision: max(1, min(payload.revision ?? 1, 1_000_000_000)), members: members,
            // Keep the group's real admins; an empty list would make every
            // member an admin from this device's point of view.
            admins: (payload.admins ?? []).filter { payload.members.contains($0) }
        )
        refreshConversations()
        for member in payload.members where member != credentials.accountId {
            try? await refreshSessions(withPeer: member)
        }
        if let stored = try storage.messages.group(id: payload.groupId) {
            try? await distributeSenderKeyIfNeeded(group: stored)
            var join = Relay_Content_GroupUpdate()
            join.action = .add
            join.target = credentials.accountId
            await sendGroupUpdateCustom(join, group: stored)
        }
        insertSystemLine("You joined via invite link", inGroup: payload.groupId)
        if let stored = try storage.messages.group(id: payload.groupId) {
            await distributeProfileToGroupMembersIfNeeded(group: stored)
        }
        return try storage.messages.groupConversationId(groupId: payload.groupId) ?? ""
    }

    func leaveGroup(_ groupId: String) async throws {
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        // Stop sharing our location with a group we're leaving.
        if let convId = try? storage.messages.groupConversationId(groupId: groupId) {
            LocationShareManager.shared.stop(in: convId)
        }
        let remaining = existing.members.filter { $0 != credentials.accountId }
        let announce = StoredGroup(
            id: existing.id, name: existing.name, distributionId: existing.distributionId,
            revision: existing.revision + 1, members: remaining,
            admins: existing.admins.filter { $0 != credentials.accountId },
            isAnnounceOnly: existing.isAnnounceOnly
        )
        await sendGroupUpdate(.leave, group: announce, target: credentials.accountId)
        try storage.messages.upsertGroup(
            id: groupId, name: existing.name, distributionId: existing.distributionId,
            revision: existing.revision + 1, members: remaining,
            admins: existing.admins.filter { $0 != credentials.accountId },
            isAnnounceOnly: existing.isAnnounceOnly
        )
        refreshConversations()
        insertSystemLine("You left", inGroup: groupId)
    }

    private func distributeProfileToGroupMembersIfNeeded(group: StoredGroup) async {
        if conversations.first(where: { $0.groupId == group.id })?.isRequest == true { return }
        let needsProfile = group.members.filter {
            $0 != credentials.accountId && profileNeedsSending(to: $0)
        }
        for member in needsProfile {
            await sendMyProfileIfNeeded(toPeer: member)
        }
    }

    /// One member failing doesn't stop the others. Reached members are recorded
    /// per message so a retry doesn't duplicate.
    private func transmitToGroup(
        _ content: Relay_Content_Content, group: StoredGroup, messageId: String, timestamp: Int64
    ) async throws {
        try await distributeSenderKeyIfNeeded(group: group)
        await distributeProfileToGroupMembersIfNeeded(group: group)

        let deliveredKey = "groupsent:\(messageId)"
        var delivered = Set(loadStringArray(deliveredKey))
        let targets = group.members.filter { $0 != credentials.accountId && !delivered.contains($0) }
        var firstError: Error?
        if sealedSenderEnabled {
            // Encrypt once with the sender key, then seal that ciphertext per
            // device: the relay still learns neither the sender nor that these
            // deliveries are one group send. A member we can't reach this way
            // (no access key, missing identity, stale mailbox) gets the
            // pairwise send instead.
            let payload = try content.serializedData()
            let fastPath = try? await sealedGroupFanOut(payload, group: group, members: targets, timestamp: timestamp)
            for member in targets {
                if fastPath?.contains(member) == true {
                    delivered.insert(member)
                    continue
                }
                do {
                    try await sendContent(payload, toPeer: member, clientTimestamp: timestamp)
                    delivered.insert(member)
                } catch {
                    firstError = firstError ?? error
                }
            }
        } else {
            // Encrypt once with the sender key; fan out the same ciphertext.
            guard let distributionId = UUID(uuidString: group.distributionId) else { throw GroupError.notFound }
            let sealed = try engine.groupEncrypt(try ContentPadding.pad(content.serializedData()), distributionId: distributionId)
            for member in targets {
                do {
                    try await sendEncrypted(sealed, toPeer: member, clientTimestamp: timestamp)
                    delivered.insert(member)
                } catch {
                    firstError = firstError ?? error
                }
            }
        }
        if let firstError {
            saveStringArray(deliveredKey, Array(delivered))
            throw firstError
        }
        try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text(deliveredKey)])
    }

    /// Sealed-sender group fan-out (see CryptoEngine.sealedGroupEncrypt).
    /// Returns the members every device of whom accepted the message.
    private func sealedGroupFanOut(
        _ payload: Data, group: StoredGroup, members: [String], timestamp: Int64
    ) async throws -> Set<String> {
        guard let distributionId = UUID(uuidString: group.distributionId), !members.isEmpty else { return [] }
        let certificate = try await senderCertificate()
        var routes: [(member: String, mailbox: String, accessKey: Data, address: ProtocolAddress)] = []
        var skipped = Set<String>()
        for member in members {
            do {
                if knownAccessKey(member) == nil { try await refreshSessions(withPeer: member) }
                guard let accessKey = knownAccessKey(member) else { skipped.insert(member); continue }
                let devices = try await knownMailboxDevices(ofPeer: member)
                guard !devices.isEmpty else { skipped.insert(member); continue }
                for device in devices {
                    guard let mailbox = device.mailboxId, !mailbox.isEmpty else { skipped.insert(member); continue }
                    let address = try ProtocolAddress(name: member, deviceId: device.id)
                    guard try engine.hasSession(with: address) else { skipped.insert(member); continue }
                    routes.append((member, mailbox, accessKey, address))
                }
            } catch {
                skipped.insert(member)
            }
        }
        routes.removeAll { skipped.contains($0.member) }
        guard !routes.isEmpty else { return [] }

        let blobs = try engine.sealedGroupEncrypt(
            try ContentPadding.pad(payload), distributionId: distributionId,
            senderCertificate: certificate, recipients: routes.map(\.address)
        )
        var failed = skipped
        for (route, blob) in zip(routes, blobs) where !failed.contains(route.member) {
            do {
                let wrapped = try await addEnvelopeLayer(
                    blob, account: route.member, deviceId: route.address.deviceId, accessKey: route.accessKey
                )
                _ = try await api.sendSealed(
                    mailboxId: route.mailbox, type: .message, content: wrapped,
                    accessKey: route.accessKey, ephemeral: false, clientTimestamp: timestamp
                )
            } catch {
                failed.insert(route.member)
            }
        }
        // A member with a failed device falls back to the pairwise path, which
        // re-sends to all of their devices; duplicates are dropped by id.
        return Set(routes.map(\.member)).subtracting(failed)
    }

    /// Sends our SKDM to members who lack it for the current distribution id,
    /// and again when a member's device list changes (a new device has no
    /// sender key yet). Tracked in kv as "member:deviceIds" per epoch.
    private func distributeSenderKeyIfNeeded(group: StoredGroup) async throws {
        guard let distributionId = UUID(uuidString: group.distributionId) else { return }
        let key = "skdm:\(group.id):\(group.distributionId)"
        let deviceKey: (String) -> String = { member in
            member + ":" + self.knownDevices(ofPeer: member).map { String($0.id) }.sorted().joined(separator: ",")
        }
        var sent = Set(loadStringArray(key))
        let targets = group.members.filter { $0 != credentials.accountId && !sent.contains(deviceKey($0)) }
        guard !targets.isEmpty else { return }

        let skdm = try engine.senderKeyDistributionMessage(distributionId: distributionId)
        var content = Relay_Content_Content()
        content.senderKeyDistribution.data = skdm
        content.senderKeyDistribution.distributionID = group.distributionId
        content.groupID = group.id
        let data = try content.serializedData()
        for member in targets {
            do {
                // The group message after it wakes them.
                try await sendContent(data, toPeer: member, clientTimestamp: Int64(Date().timeIntervalSince1970 * 1000),
                                      wake: false)
                sent.insert(deviceKey(member))
            } catch {
                log.warning("SKDM send failed: \(error)")
            }
        }
        saveStringArray(key, Array(sent))
    }

    private func sendGroupUpdate(_ action: Relay_Content_GroupUpdate.Action, group: StoredGroup, target: String) async {
        var update = Relay_Content_GroupUpdate()
        update.action = action
        update.target = target
        await sendGroupUpdateCustom(update, group: group)
    }

    private static func randomInviteKey() -> Data {
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return key
    }

    /// A group id must be a random UUID that can't be mistaken for an account:
    /// group and 1:1 conversations share one key space.
    static func isValidGroupId(_ id: String, ownAccount: String) -> Bool {
        UUID(uuidString: id) != nil && id != ownAccount && id != relayLocalAccount && !RelayTeam.isTeam(id)
    }

    private func sendGroupUpdateCustom(
        _ update: Relay_Content_GroupUpdate, group: StoredGroup,
        to recipients: [String]? = nil, includeInviteKey: Bool = true
    ) async {
        var u = update
        u.actor = credentials.accountId
        u.name = group.name
        u.revision = group.revision
        // Full roster, admins and epoch: there is no server-side group state.
        u.members = group.members
        u.admins = group.admins
        u.distributionID = group.distributionId
        if includeInviteKey, let inviteKey = groupInviteKey(group.id) { u.inviteKey = inviteKey }
        var content = Relay_Content_Content()
        content.groupUpdate = u
        content.groupID = group.id
        content.senderAccountID = credentials.accountId
        content.senderDeviceID = credentials.deviceId
        guard let data = try? content.serializedData() else { return }
        for member in recipients ?? group.members where member != credentials.accountId {
            try? await sendContent(data, toPeer: member, clientTimestamp: Int64(Date().timeIntervalSince1970 * 1000),
                                   wake: false)
        }
    }

    /// Fans pre-encrypted ciphertext (e.g. sender-key) to every device of
    /// `account`, with the same mismatch retry as 1:1 sends.
    private func sendEncrypted(_ message: SecureMessage, toPeer account: String, clientTimestamp: Int64) async throws {
        guard socket != nil else { throw RelayWebSocketError.notConnected }
        try requireAcknowledgedIdentity(forPeer: account)
        var devices = try await knownMailboxDevices(ofPeer: account)
        func payloads(for devices: [PeerDevice]) -> [(mailboxId: String, payload: DeviceMessagePayload)] {
            devices.compactMap { device in
                guard let mailboxId = device.mailboxId, !mailboxId.isEmpty else { return nil }
                return (
                    mailboxId,
                    DeviceMessagePayload(deviceId: device.id, registrationId: device.registrationId, message: message)
                )
            }
        }
        let firstRoundIds = Set(devices.map { $0.id })
        var outcome = try await sendMailboxPayloads(payloads(for: devices), clientTimestamp: clientTimestamp)
        if case .mismatchedDevices(let missing, _, let stale) = outcome {
            try await refreshSessions(withPeer: account)
            try requireAcknowledgedIdentity(forPeer: account)
            devices = try await knownMailboxDevices(ofPeer: account)
            let retryIds = Set(missing).subtracting(firstRoundIds).union(Set(stale))
            if !retryIds.isEmpty {
                let retryDevices = devices.filter { retryIds.contains($0.id) }
                outcome = try await sendMailboxPayloads(payloads(for: retryDevices), clientTimestamp: clientTimestamp)
                if case .mismatchedDevices(let m2, let e2, let s2) = outcome, e2.isEmpty {
                    let allAddressedIds = firstRoundIds.union(retryIds)
                    if Set(m2 + s2).isSubset(of: allAddressedIds) {
                        outcome = .ok(serverTimestamp: 0)
                    }
                }
            } else {
                outcome = .ok(serverTimestamp: 0)
            }
        }
        guard case .ok = outcome else {
            throw RelayAPIError.http(status: 0, message: "group send rejected: \(outcome)")
        }
    }

    /// `authenticatedSender` is the identity proven by decryption (sealed-sender
    /// certificate or ratchet) and is the source of truth for authorization.
    func handleGroupUpdate(_ info: GroupUpdateInfo, authenticatedSender: String?) async {
        let existing = try? storage.messages.group(id: info.groupId)

        // 1. Only an authenticated sender changes a group, and a claimed
        //    `actor` must be them. Without one the update is dropped rather
        //    than trusting the actor named inside it.
        guard let actor = authenticatedSender, !actor.isEmpty else {
            log.warning("group update without an authenticated sender; dropping")
            return
        }
        if !info.actor.isEmpty, info.actor != actor {
            log.warning("group update: actor != authenticated sender; dropping")
            return
        }
        // A sender whose safety number changed and hasn't been accepted can't
        // change the group: a relay posing as an admin would start here.
        guard actor == credentials.accountId || IdentityAcknowledgement.isSettled(peer: actor, storage: storage) else {
            log.warning("group update from an unaccepted safety number; dropping")
            return
        }
        // Revisions only ever step by one per change; an implausible jump would
        // overflow our own `revision + 1` later and wedge every admin action.
        guard info.revision >= 0, info.revision <= (existing?.revision ?? 0) + 100_000 else {
            log.warning("group update: implausible revision; dropping")
            return
        }

        // 2. Authorization. With no local state, trust the authenticated actor
        //    adding us. Otherwise only admins change group state, any member may
        //    leave, and a link-joiner may add only themselves by echoing the
        //    current invite capability. Legacy groups with no admins are open.
        let isBootstrap = (existing == nil)
        if isBootstrap {
            // Only accept a brand-new group from someone who is in it, that
            // includes us, and whose id can't collide with a 1:1 chat.
            guard Self.isValidGroupId(info.groupId, ownAccount: credentials.accountId),
                  info.members.contains(actor),
                  info.members.contains(credentials.accountId),
                  info.action == .create || info.action == .add
            else {
                log.warning("group update: rejected bootstrap for unknown group")
                return
            }
        }
        let actorIsAdmin = existing.map { Self.isGroupAdmin(actor, in: $0) } ?? true
        let wasMember = existing?.members.contains(credentials.accountId) ?? false
        let isSelfDeparture = (info.action == .leave || info.action == .remove) && info.target == actor
            && (existing?.members.contains(actor) ?? false)
        let isValidSelfJoin = info.action == .add && info.target == actor
            && !info.inviteKey.isEmpty && groupInviteKey(info.groupId) == info.inviteKey
        guard isBootstrap || actorIsAdmin || isSelfDeparture || isValidSelfJoin else {
            log.warning("group update: \(String(describing: info.action)) from non-admin; dropping")
            return
        }
        // An admin change older than what we have (delayed or replayed) would
        // roll the roster back, e.g. re-adding someone since removed.
        if let existing, !isSelfDeparture, !isValidSelfJoin, info.revision < existing.revision {
            log.warning("group update: stale revision; dropping")
            return
        }

        // Store the invite capability only from authorized senders, never from
        // a self-join echo.
        if !info.inviteKey.isEmpty, isBootstrap || actorIsAdmin {
            setGroupInviteKey(info.groupId, info.inviteKey)
        }
        // Silent capability broadcast: nothing else to apply.
        if info.action == .unknown { return }

        // 3. We were removed by an admin.
        if info.action == .remove, info.target == credentials.accountId, let existing {
            do {
                try storage.messages.upsertGroup(
                    id: info.groupId, name: existing.name, distributionId: existing.distributionId,
                    revision: max(info.revision, existing.revision),
                    members: existing.members.filter { $0 != credentials.accountId },
                    admins: existing.admins
                )
                refreshConversations()
                if let line = systemLine(for: info) { insertSystemLine(line, inGroup: info.groupId) }
            } catch { log.warning("group remove(self) failed: \(error)") }
            return
        }

        // 4. Metadata-only actions carry their payload directly.
        switch info.action {
        case .describe:
            do {
                try storage.messages.setGroupDescription(id: info.groupId, description: info.description)
                refreshConversations()
                if let line = systemLine(for: info) { insertSystemLine(line, inGroup: info.groupId) }
            } catch { log.warning("group description update failed: \(error)") }
            return
        case .avatar where !info.avatarId.isEmpty:
            Task {
                do {
                    let ciphertext = try await api.downloadAttachment(id: info.avatarId)
                    let opened = try AttachmentCipher.open(ciphertext, key: info.avatarKey, digest: info.avatarDigest)
                    guard let data = SafeImage.avatarJPEG(from: opened) else { return }
                    if SensitiveContent.isRestricted, await SensitiveContent.isSensitive(imageData: data) { return }
                    try storage.messages.setGroupAvatar(id: info.groupId, avatarData: data)
                    refreshConversations()
                } catch { log.warning("group avatar download failed: \(error)") }
            }
            return
        case .promoteAdmin, .demoteAdmin:
            // An empty admin list would make every member an admin; a group
            // with admins never goes back to that.
            if info.admins.isEmpty, !(existing?.admins.isEmpty ?? true) {
                log.warning("group update: refusing an empty admin list")
                return
            }
            do {
                try storage.messages.setGroupAdmins(id: info.groupId, admins: info.admins)
                refreshConversations()
                if let line = systemLine(for: info) { insertSystemLine(line, inGroup: info.groupId) }
            } catch { log.warning("group admin update failed: \(error)") }
            return
        case .setAnnounceOnly:
            do {
                try storage.messages.setGroupAnnounceOnly(id: info.groupId, isAnnounceOnly: info.announceOnly)
                refreshConversations()
                if let line = systemLine(for: info) { insertSystemLine(line, inGroup: info.groupId) }
            } catch { log.warning("group announce-only update failed: \(error)") }
            return
        case .setScreenSecurity:
            do {
                try storage.messages.setGroupScreenSecurity(id: info.groupId, enabled: info.screenSecurity)
                refreshConversations()
                if let line = systemLine(for: info) { insertSystemLine(line, inGroup: info.groupId) }
            } catch { log.warning("group screen-security update failed: \(error)") }
            return
        default:
            break
        }

        // 5. Roster actions (create/add/remove/leave/rename).
        let newMembers: [String]
        let newAdmins: [String]
        let newName: String
        let distributionId: String
        if isSelfDeparture, let existing {
            // Never adopt the sender's lists here: self-departure bypasses the
            // admin check, so that would let any member make themselves sole
            // admin and reroute the group.
            newMembers = existing.members.filter { $0 != actor }
            var admins = existing.admins.filter { $0 != actor }
            // The last admin left: the same remaining member becomes admin on
            // every device, rather than the group falling open to everyone.
            if admins.isEmpty, !existing.admins.isEmpty, let heir = newMembers.sorted().first {
                admins = [heir]
            }
            newAdmins = admins
            newName = existing.name
            distributionId = existing.distributionId
        } else if isBlocked(actor), let existing {
            // A blocked admin gets this far only for someone else's removal
            // (see EnvelopeProcessor): apply just that, never their lists.
            newMembers = existing.members.filter { $0 != info.target }
            newAdmins = existing.admins.filter { $0 != info.target }
            newName = existing.name
            distributionId = info.distributionId.isEmpty ? existing.distributionId : info.distributionId
        } else if isValidSelfJoin && !isBootstrap && !actorIsAdmin, let existing {
            // A link-joiner may only add themselves; never take a non-admin's
            // roster, admins, name or epoch.
            newMembers = existing.members.contains(actor) ? existing.members : existing.members + [actor]
            newAdmins = existing.admins
            newName = existing.name
            distributionId = existing.distributionId
        } else {
            // Authorized sender: trust the full lists, falling back to the delta
            // when only a target is given.
            var members = info.members.isEmpty ? (existing?.members ?? []) : info.members
            if info.members.isEmpty {
                switch info.action {
                case .add where !info.target.isEmpty:
                    if !members.contains(info.target) { members.append(info.target) }
                case .remove, .leave:
                    members.removeAll { $0 == info.target }
                default:
                    break
                }
            }
            newMembers = members
            newAdmins = (info.admins.isEmpty ? (existing?.admins ?? [actor]) : info.admins)
                .filter { newMembers.contains($0) }
            newName = info.name.isEmpty ? (existing?.name ?? "") : info.name
            // Adopt a rotated epoch so our next send uses a key a removed member
            // can't read.
            distributionId = !info.distributionId.isEmpty
                ? info.distributionId
                : (existing?.distributionId ?? UUID().uuidString)
        }
        do {
            try storage.messages.upsertGroup(
                id: info.groupId, name: newName, distributionId: distributionId,
                // A leave or link join bypasses the admin check, so it never
                // moves the revision (an inflated one would make every later
                // admin change look stale here).
                revision: (isSelfDeparture || (isValidSelfJoin && !actorIsAdmin))
                    ? (existing?.revision ?? 0)
                    : max(info.revision, existing?.revision ?? 0),
                members: newMembers, admins: newAdmins
            )
            // Added by someone we've never chatted with to a group we weren't in
            // (new, or one we left or deleted as a request): a request.
            if !wasMember, actor != credentials.accountId, !hasAcceptedChat(with: actor),
               let convoId = try? storage.messages.groupConversationId(groupId: info.groupId) {
                try? storage.messages.setConversationAccepted(convoId, accepted: false)
                // Block and Report on the request act on whoever added us.
                try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                          [.text(Self.groupAddedByKey(info.groupId)), .blob(Data(actor.utf8))])
            }
            refreshConversations()
            if let convoId = try? storage.messages.groupConversationId(groupId: info.groupId) {
                refreshActiveMessages(ifShowing: convoId)
            }
            // Names arrive via profiles and certificates, never a relay lookup.
            if newMembers.contains(credentials.accountId),
               let stored = try? storage.messages.group(id: info.groupId) {
                await distributeProfileToGroupMembersIfNeeded(group: stored)
            }
            if let line = systemLine(for: info) { insertSystemLine(line, inGroup: info.groupId) }
            // Non-sealed groups use sender keys: share ours with new members and
            // mint a fresh one after an epoch rotation.
            if !sealedSenderEnabled, newMembers.contains(credentials.accountId),
               let stored = try? storage.messages.group(id: info.groupId) {
                try? await distributeSenderKeyIfNeeded(group: stored)
            }
        } catch {
            log.warning("group update failed: \(error)")
        }
    }

    private func systemLine(for info: GroupUpdateInfo) -> String? {
        // "You" and "you" for this account, so an invite reads "Sam added you".
        let me = credentials.accountId
        let actor = info.actor == me ? "You" : displayName(forAccount: info.actor)
        let target = info.target == me ? "you" : displayName(forAccount: info.target)
        switch info.action {
        case .create: return "\(actor) created the group"
        case .add: return "\(actor) added \(target)"
        case .remove: return "\(actor) removed \(target)"
        case .leave: return "\(actor) left"
        case .rename: return "\(actor) renamed the group to \"\(info.name)\""
        case .describe: return "\(actor) updated the group description"
        case .avatar: return "\(actor) updated the group photo"
        case .promoteAdmin: return "\(actor) made \(target) an admin"
        case .demoteAdmin: return "\(actor) removed \(target) as admin"
        case .setAnnounceOnly: return info.announceOnly
            ? "\(actor) turned on announce-only mode"
            : "\(actor) turned off announce-only mode"
        case .setScreenSecurity: return info.screenSecurity
            ? "\(actor) turned on screenshot protection"
            : "\(actor) turned off screenshot protection"
        case .unknown: return nil
        }
    }

    // MARK: - Admin management

    func promoteAdmin(in groupId: String, account: String) async throws {
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(existing)
        let admins = existing.admins.contains(account) ? existing.admins : existing.admins + [account]
        try storage.messages.setGroupAdmins(id: groupId, admins: admins)
        guard let grp = try? storage.messages.group(id: groupId) else { return }
        var update = Relay_Content_GroupUpdate()
        update.action = .promoteAdmin
        update.target = account
        update.admins = admins
        await sendGroupUpdateCustom(update, group: grp)
        insertSystemLine("\(displayName(forAccount: credentials.accountId)) made \(displayName(forAccount: account)) an admin", inGroup: groupId)
        refreshConversations()
    }

    func demoteAdmin(in groupId: String, account: String) async throws {
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(existing)
        let admins = existing.admins.filter { $0 != account }
        try storage.messages.setGroupAdmins(id: groupId, admins: admins)
        guard let grp = try? storage.messages.group(id: groupId) else { return }
        var update = Relay_Content_GroupUpdate()
        update.action = .demoteAdmin
        update.target = account
        update.admins = admins
        await sendGroupUpdateCustom(update, group: grp)
        insertSystemLine("\(displayName(forAccount: credentials.accountId)) removed \(displayName(forAccount: account)) as admin", inGroup: groupId)
        refreshConversations()
    }

    func setAnnounceOnly(_ enabled: Bool, in groupId: String) async throws {
        guard let existing = try storage.messages.group(id: groupId) else { throw GroupError.notFound }
        try requireGroupAdmin(existing)
        try storage.messages.setGroupAnnounceOnly(id: groupId, isAnnounceOnly: enabled)
        guard let grp = try? storage.messages.group(id: groupId) else { return }
        var update = Relay_Content_GroupUpdate()
        update.action = .setAnnounceOnly
        update.announceOnly = enabled
        await sendGroupUpdateCustom(update, group: grp)
        let line = enabled ? "You turned on announce-only mode" : "You turned off announce-only mode"
        insertSystemLine(line, inGroup: groupId)
        refreshConversations()
    }

    func isAdmin(in conversationId: String) -> Bool {
        guard let grp = group(for: conversationId) else { return false }
        return grp.admins.contains(credentials.accountId)
    }

    func isAnnounceOnly(conversationId: String) -> Bool {
        group(for: conversationId)?.isAnnounceOnly ?? false
    }

    // MARK: - Polls

    func sendPoll(question: String, options: [String], multiSelect: Bool, in conversationId: String) async {
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let localId = UUID().uuidString
        var poll = Relay_Content_PollMessage()
        poll.question = question
        poll.options = options
        poll.multiSelect = multiSelect
        poll.timestamp = timestamp
        var content = Relay_Content_Content()
        content.poll = poll
        content.senderAccountID = credentials.accountId
        content.senderDeviceID = credentials.deviceId
        refreshActiveMessages(ifShowing: conversationId)
        do {
            let pollPayload = PollPayload(question: question, options: options, multiSelect: multiSelect)
            let pollBody = "__poll__:" + (pollPayload.encode() ?? question)
            try storage.messages.insertMessage(
                id: localId, conversationId: conversationId, isOutgoing: true,
                body: pollBody, timestamp: timestamp, status: .sending
            )
            guard let data = try? content.serializedData() else { return }
            let targets = pollTargets(for: conversationId, content: &content)
            for peer in targets {
                try await sendContent(data, toPeer: peer, clientTimestamp: timestamp)
            }
            try? storage.messages.updateStatus(messageId: localId, status: .sent)
        } catch {
            log.warning("poll send failed: \(error)")
            try? storage.messages.updateStatus(messageId: localId, status: .failed)
        }
    }

    func sendPollVote(pollAuthor: String, pollTimestamp: Int64, selectedOptions: [Int], in conversationId: String) async {
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        try? storage.messages.upsertPollVote(
            conversationId: conversationId, pollAuthor: pollAuthor, pollTimestamp: pollTimestamp,
            voterAccount: credentials.accountId, selectedOptions: selectedOptions, votedAt: timestamp
        )
        refreshActiveMessages(ifShowing: conversationId)
        var vote = Relay_Content_PollVote()
        vote.pollAuthor = pollAuthor
        vote.pollTimestamp = pollTimestamp
        vote.selectedOptions = selectedOptions.map { UInt32($0) }
        vote.timestamp = timestamp
        var content = Relay_Content_Content()
        content.pollVote = vote
        content.senderAccountID = credentials.accountId
        content.senderDeviceID = credentials.deviceId
        guard let data = try? content.serializedData() else { return }
        let targets = pollTargets(for: conversationId, content: &content)
        for peer in targets {
            try? await sendContent(data, toPeer: peer, clientTimestamp: timestamp, wake: false)
        }
    }

    private func pollTargets(for conversationId: String, content: inout Relay_Content_Content) -> [String] {
        if let grp = group(for: conversationId) {
            content.groupID = grp.id
            return grp.members.filter { $0 != credentials.accountId }
        }
        if let peer = try? peerAccount(for: conversationId) {
            return [peer]
        }
        return []
    }

    func pollVotes(conversationId: String, pollAuthor: String, pollTimestamp: Int64) -> [StoredPollVote] {
        (try? storage.messages.pollVotes(conversationId: conversationId, pollAuthor: pollAuthor, pollTimestamp: pollTimestamp)) ?? []
    }

    private func loadStringArray(_ key: String) -> [String] {
        guard let data = try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(key)]
        ).first?.first?.data else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    private func saveStringArray(_ key: String, _ value: [String]) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)", [.text(key), .blob(data)]
        )
    }

    /// Invite capability for link self-joins, stored in kv.
    private func groupInviteKey(_ groupId: String) -> Data? {
        try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text("ginvkey:\(groupId)")]
        ).first?.first?.data
    }

    private func setGroupInviteKey(_ groupId: String, _ key: Data) {
        try? storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
            [.text("ginvkey:\(groupId)"), .blob(key)]
        )
    }

    // MARK: - Attachments

    /// Plaintext, held only in memory.
    struct PendingAttachment {
        let data: Data
        let contentType: String
        let filename: String?
        let width: Int
        let height: Int
    }

    /// Caches the ciphertext; decryption happens in memory at display time.
    /// `userInitiated`: tapped to open or download. Automatic downloads (a
    /// bubble scrolling into view) wait for Wi-Fi when Wi-Fi Only Downloads
    /// is on, and while iOS Low Data Mode is on; a tap always downloads.
    func downloadAttachment(_ attachment: StoredAttachment, in conversationId: String,
                            userInitiated: Bool = false) async {
        if attachmentStore.exists(attachment.id) {
            try? storage.messages.markAttachmentDownloaded(id: attachment.id)
            return
        }
        if !userInitiated && holdsAutomaticDownloads { return }
        // The bubble, the viewer and the gallery can all ask at once: one download.
        if let running = attachmentDownloads[attachment.id] {
            await running.value
            return
        }
        let task = Task { await fetchAttachment(attachment, in: conversationId) }
        attachmentDownloads[attachment.id] = task
        await task.value
        attachmentDownloads[attachment.id] = nil
    }

    private var attachmentDownloads: [String: Task<Void, Never>] = [:]

    /// Media waits for a tap instead of downloading by itself.
    var holdsAutomaticDownloads: Bool {
        isLowDataMode || (UserDefaults.standard.bool(forKey: "relay.wifiOnlyDownload") && !isOnWifi)
    }

    /// Tries again after a dropped connection or a relay error, not after a
    /// refusal (a 4xx: expired or missing), which won't change.
    private func fetchAttachment(_ attachment: StoredAttachment, in conversationId: String) async {
        for attempt in 1...3 {
            do {
                let ciphertext = if let backup = Self.parseHistoryAttachmentId(attachment.id) {
                    try await historyAttachment(index: backup.index, parts: backup.parts, digest: attachment.digest)
                } else {
                    try await api.downloadAttachment(id: attachment.id)
                }
                try attachmentStore.write(ciphertext, for: attachment.id)
                try storage.messages.markAttachmentDownloaded(id: attachment.id)
                refreshActiveMessages(ifShowing: conversationId)
                return
            } catch {
                log.error("attachment download failed (attempt \(attempt)): \(error)")
                if case RelayAPIError.http(let status, _) = error, (400..<500).contains(status), status != 408, status != 429 {
                    return
                }
                guard attempt < 3, !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(Double(attempt) * 2))
            }
        }
    }

    /// Deletes cached ciphertext for received attachments, which can be fetched
    /// again. Outgoing and Note to Self media may exist only here, so they stay.
    func clearCachedMedia() async throws {
        let rows = try storage.database.query(
            """
            SELECT a.id FROM attachments a
            JOIN messages m ON a.message_id = m.id
            JOIN conversations c ON m.conversation_id = c.id
            WHERE a.downloaded = 1 AND m.is_outgoing = 0 AND c.peer_account != ?
            """,
            [.text(noteToSelfAccount)]
        )
        for row in rows {
            guard let id = row.first?.string else { continue }
            attachmentStore.delete(id)
            try storage.database.run("UPDATE attachments SET downloaded = 0 WHERE id = ?", [.text(id)])
        }
        if let active = activeConversationId { refreshActiveMessages(ifShowing: active) }
    }

    /// Readable text for a message body (location, notepad and similar
    /// special messages have their own wording).
    static func bannerText(_ body: String) -> String {
        if body.hasPrefix(locationPrefix) { return "📍 Location" }
        if body.hasPrefix(viewOncePrefix) { return "View-once media" }
        return Spoilers.redact(body)
    }

    /// The voice message after `clip` in its chat, decrypted, for playing on.
    func nextVoiceClip(after clip: VoicePlaybackCenter.Clip) async -> (VoicePlaybackCenter.Clip, Data)? {
        guard let messages = try? storage.messages.messages(in: clip.conversationId) else { return nil }
        guard let next = messages.first(where: {
            $0.timestamp > clip.timestamp && !$0.isDeleted
                && !$0.body.hasPrefix(Self.viewOncePrefix) && $0.attachments.contains(where: \.isAudio)
        }), let audio = next.attachments.first(where: \.isAudio) else { return nil }
        if !audio.isDownloaded { await downloadAttachment(audio, in: clip.conversationId) }
        guard let data = attachmentPlaintext(audio) else { return nil }
        let title = next.isOutgoing ? "You" : displayName(forAccount: next.senderAccount
            ?? conversations.first { $0.id == clip.conversationId }?.peerAccount ?? "")
        return (.init(attachmentId: audio.id, conversationId: clip.conversationId,
                      timestamp: next.timestamp, title: title), data)
    }

    func editHistory(of messageId: String) -> [(body: String, replacedAt: Int64)] {
        (try? storage.messages.editHistory(messageId: messageId)) ?? []
    }

    /// The preview that came with (or was sent with) a message.
    func linkPreview(forMessage id: String) -> MessageStore.LinkPreview? {
        try? storage.messages.linkPreview(messageId: id)
    }

    /// The newest few messages, oldest first, for the chat-list preview.
    func recentMessages(in conversationId: String, limit: Int) -> [StoredMessage] {
        (try? storage.messages.messages(in: conversationId, limit: limit)) ?? []
    }

    /// For MediaGalleryView, which can open while another conversation is active.
    func allMessages(in conversationId: String) throws -> [StoredMessage] {
        try storage.messages.messages(in: conversationId)
    }

    /// View-once media is never forwarded.
    func forward(_ message: StoredMessage, to conversationId: String) async {
        guard !message.body.hasPrefix(Self.viewOncePrefix) else { return }
        var pending: [PendingAttachment] = []
        for attachment in message.attachments {
            if !attachmentStore.exists(attachment.id) {
                await downloadAttachment(attachment, in: message.conversationId)
            }
            guard let data = attachmentPlaintext(attachment) else { continue }
            pending.append(PendingAttachment(
                data: data, contentType: attachment.contentType, filename: attachment.filename,
                width: attachment.width, height: attachment.height
            ))
        }
        guard !message.body.isEmpty || !pending.isEmpty else { return }
        await sendMessage(message.body, in: conversationId, attachments: pending,
                          linkPreview: try? storage.messages.linkPreview(messageId: message.id))
    }

    static let viewOncePrefix = "~once~"
    /// Also used by MessageStore's chat-list preview and the NSE.
    static let stickerMarker = "__sticker__"

    func attachmentPlaintext(_ attachment: StoredAttachment) -> Data? {
        guard let ciphertext = try? attachmentStore.read(attachment.id) else { return nil }
        return try? AttachmentCipher.open(ciphertext, key: attachment.key, digest: attachment.digest)
    }

    func sendReceipt(
        _ type: Relay_Content_ReceiptMessage.TypeEnum,
        timestamps: [Int64],
        toPeer account: String,
        groupId: String? = nil
    ) async {
        // Nothing tells a requester (or someone we blocked) their message
        // arrived or was seen.
        if isBlocked(account) { return }
        if let groupId {
            if conversations.first(where: { $0.groupId == groupId })?.isRequest == true { return }
        } else if (try? storage.messages.isMessageRequest(peer: account)) == true {
            return
        }
        // Not the instant the message arrived (see afterTimingJitter); merged
        // with others for the same recipient while it waits.
        let key = ReceiptKey(type: type, peer: account, groupId: groupId)
        if pendingReceipts[key] != nil {
            pendingReceipts[key]?.append(contentsOf: timestamps)
            return
        }
        pendingReceipts[key] = timestamps
        afterTimingJitter(seconds: 1...6) { [weak self] in
            guard let self, let batch = self.pendingReceipts.removeValue(forKey: key), !batch.isEmpty else { return }
            // Blocked or turned into a request while waiting: nothing goes out.
            if self.isBlocked(account) { return }
            if let groupId {
                if self.conversations.first(where: { $0.groupId == groupId })?.isRequest == true { return }
            } else if (try? self.storage.messages.isMessageRequest(peer: account)) == true {
                return
            }
            var content = Relay_Content_Content()
            content.receipt.type = type
            content.receipt.messageTimestamps = batch
            if let groupId { content.groupID = groupId }
            guard let data = try? content.serializedData() else { return }
            await self.deliver(DeliveryQueue.Item(peer: account, kind: .receipt, content: data,
                                                  clientTimestamp: Int64(Date().timeIntervalSince1970 * 1000)))
        }
    }

    /// On a device mismatch, re-fetches bundles and retries once.
    func sendContent(
        _ plaintext: Data,
        toPeer account: String,
        clientTimestamp: Int64,
        ephemeral: Bool = false,
        silent: Bool = false,
        wake: Bool = true,
        skipping: UInt32? = nil
    ) async throws {
        // `wake: false` only skips the push: still queued reliably and still
        // identity-checked. `silent` (receipts) is best effort and skips both.
        let noPush = !wake
        // Receipts (silent) and typing (ephemeral) carry nothing; they may go
        // out while a safety-number change is pending.
        if !ephemeral && !silent {
            do {
                try requireAcknowledgedIdentity(forPeer: account)
            } catch is SafetyNumberChangedError {
                // Someone signed out everywhere has no key to check: the
                // refresh throws "no devices" and the message waits; the check
                // runs again when they sign in. Otherwise the refresh may let
                // the key directory confirm the new key.
                try await refreshSessions(withPeer: account)
                try requireAcknowledgedIdentity(forPeer: account)
            }
        }
        // Pad ephemeral frames too, so size doesn't reveal the message kind.
        let payloadPlaintext = try ContentPadding.pad(plaintext)
        // Fail closed: a missing access key (or a relay withholding it) must not
        // fall back to an authenticated send that reveals the sender.
        if sealedSenderEnabled {
            guard await recipientSupportsSealed(account) else {
                throw MessagingError.recipientCannotReceivePrivately
            }
            try await sendContentSealed(
                payloadPlaintext, toPeer: account,
                clientTimestamp: clientTimestamp, ephemeral: ephemeral, silent: silent, noPush: noPush,
                skipping: skipping
            )
            return
        }
        guard socket != nil else { throw RelayWebSocketError.notConnected }
        var devices = try await knownMailboxDevices(ofPeer: account)
        // The server reports every other device as missing, including ones we
        // just delivered to, so the retry must skip round-1 devices.
        let firstRoundIds = Set(devices.map { $0.id })
        var payloads = try buildMailboxPayloads(payloadPlaintext, forPeer: account, devices: devices)
        var outcome = try await sendMailboxPayloads(
            payloads,
            clientTimestamp: clientTimestamp,
            ephemeral: ephemeral,
            silent: silent,
            noPush: noPush
        )
        if case .mismatchedDevices(let missing, _, let stale) = outcome {
            try await refreshSessions(withPeer: account)
            if !ephemeral && !silent {
                try requireAcknowledgedIdentity(forPeer: account)
            }
            devices = try await knownMailboxDevices(ofPeer: account)
            // Newly discovered devices plus stale ones; re-sending to round-1
            // devices would duplicate.
            let retryIds = Set(missing).subtracting(firstRoundIds).union(Set(stale))
            if !retryIds.isEmpty {
                let retryDevices = devices.filter { retryIds.contains($0.id) }
                payloads = try buildMailboxPayloads(payloadPlaintext, forPeer: account, devices: retryDevices)
                outcome = try await sendMailboxPayloads(
                    payloads,
                    clientTimestamp: clientTimestamp,
                    ephemeral: ephemeral,
                    silent: silent,
                    noPush: noPush
                )
                // Remaining missing/stale devices that were all addressed count as success.
                if case .mismatchedDevices(let m2, let e2, let s2) = outcome, e2.isEmpty {
                    let allAddressedIds = firstRoundIds.union(retryIds)
                    if Set(m2 + s2).isSubset(of: allAddressedIds) {
                        outcome = .ok(serverTimestamp: 0)
                    }
                }
            } else {
                outcome = .ok(serverTimestamp: 0)
            }
        }
        guard case .ok = outcome else {
            throw RelayAPIError.http(status: 0, message: "send rejected: \(outcome)")
        }
    }

    /// True once we know their access key; fetches the bundle once if needed.
    private func recipientSupportsSealed(_ account: String) async -> Bool {
        if knownAccessKey(account) != nil { return true }
        try? await refreshSessions(withPeer: account)
        return knownAccessKey(account) != nil
    }

    /// Unlike the WebSocket path there's no device-mismatch verdict, so this
    /// relies on the local device list (kept current by `DeviceListChanged` and
    /// bundle refreshes).
    private func sendContentSealed(
        _ plaintext: Data,
        toPeer account: String,
        clientTimestamp: Int64,
        ephemeral: Bool,
        silent: Bool = false,
        noPush: Bool = false,
        skipping: UInt32? = nil
    ) async throws {
        let certificate = try await senderCertificate()
        if knownAccessKey(account) == nil {
            try await refreshSessions(withPeer: account)
        }
        guard knownAccessKey(account) != nil else {
            throw RelayAPIError.http(status: 403, message: "recipient has not enabled sealed sender")
        }

        // A 403 usually means a rotated mailbox or access key: refresh once and
        // retry only the failed devices.
        // `skipping`: a device that already has it, over Bluetooth.
        let devices = try await knownMailboxDevices(ofPeer: account).filter { $0.id != skipping }
        var failed = try await sealedSendPass(
            plaintext, toPeer: account, devices: devices, certificate: certificate,
            clientTimestamp: clientTimestamp, ephemeral: ephemeral, silent: silent, noPush: noPush
        )
        guard !failed.isEmpty else { return }

        try await refreshSessions(withPeer: account)
        let refreshedDevices = try await knownMailboxDevices(ofPeer: account)
        let failedIds = Set(failed.map { $0.id })
        let retryDevices = refreshedDevices.filter { failedIds.contains($0.id) }
        failed = try await sealedSendPass(
            plaintext, toPeer: account, devices: retryDevices, certificate: certificate,
            clientTimestamp: clientTimestamp, ephemeral: ephemeral, silent: silent, noPush: noPush
        )
        if !failed.isEmpty {
            throw RelayAPIError.http(status: 403, message: "sealed delivery rejected")
        }
    }

    /// Returns the devices that got a retryable 403; other errors throw.
    private func sealedSendPass(
        _ plaintext: Data,
        toPeer account: String,
        devices: [PeerDevice],
        certificate: Data,
        clientTimestamp: Int64,
        ephemeral: Bool,
        silent: Bool = false,
        noPush: Bool = false
    ) async throws -> [PeerDevice] {
        // Re-read each pass so a refresh in between takes effect.
        guard let accessKey = knownAccessKey(account) else { return devices }
        var failed: [PeerDevice] = []
        for device in devices {
            guard let mailboxId = device.mailboxId, !mailboxId.isEmpty else { continue }
            let address = try ProtocolAddress(name: account, deviceId: device.id)
            if !(try engine.hasSession(with: address)) {
                try await refreshSessions(withPeer: account)
            }
            let sealed: Data
            do {
                sealed = try await addEnvelopeLayer(
                    try engine.sealedEncrypt(plaintext, for: address, senderCertificate: certificate),
                    account: account, deviceId: device.id, accessKey: accessKey
                )
            } catch is EnvelopeKeyMissing {
                failed.append(device)
                continue
            }
            do {
                _ = try await api.sendSealed(
                    mailboxId: mailboxId,
                    type: .message,
                    content: sealed,
                    accessKey: accessKey,
                    ephemeral: ephemeral,
                    silent: silent,
                    noPush: noPush
                )
            } catch let RelayAPIError.http(status, _) where status == 403 {
                failed.append(device)
            }
        }
        return failed
    }

    private func buildMailboxPayloads(
        _ plaintext: Data,
        forPeer account: String,
        devices: [PeerDevice]
    ) throws -> [(mailboxId: String, payload: DeviceMessagePayload)] {
        try devices.map { device in
            guard let mailboxId = device.mailboxId, !mailboxId.isEmpty else {
                throw RelayAPIError.malformedResponse
            }
            let address = try ProtocolAddress(name: account, deviceId: device.id)
            return (
                mailboxId,
                DeviceMessagePayload(
                    deviceId: device.id,
                    registrationId: device.registrationId,
                    message: try engine.encrypt(plaintext, for: address)
                )
            )
        }
    }

    func knownAccessKey(_ account: String) -> Data? {
        if let key = peerAccessKeys[account] { return key }
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text("ak:\(account)")]
        ).first?.first?.data) ?? nil, data.count == 32 else { return nil }
        peerAccessKeys[account] = data
        return data
    }

    func rememberAccessKey(_ key: Data?, for account: String) {
        peerAccessKeys[account] = key
        if let key {
            try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                      [.text("ak:\(account)"), .blob(key)])
        } else {
            try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text("ak:\(account)")])
        }
    }

    /// Anonymous bundle fetch; nil (after forgetting the key) when the relay
    /// rejects the access key, so the caller falls back to the signed fetch.
    private func fetchBundlesAnonymously(_ account: String, accessKey: Data) async throws -> [PeerPreKeyBundle]? {
        do {
            return try await api.fetchPreKeyBundlesSealed(account: account, accessKey: accessKey)
        } catch RelayAPIError.http(status: 403, _) {
            rememberAccessKey(nil, for: account)
            return nil
        }
    }

    func refreshSessions(withPeer account: String) async throws {
        var devicesServed = false
        defer {
            if account != credentials.accountId {
                let served = devicesServed
                Task { await self.refreshTransparency(peer: account, devicesServed: served) }
            }
        }
        let bundles: [PeerPreKeyBundle]
        // With an access key the fetch is anonymous. Contacts hand us theirs in
        // their profile update; for someone we haven't heard from, look up their
        // certificate username in the blinded directory to get it. A 403 means
        // the key was rotated. The signed fetch is the last resort, for an
        // older client that isn't in the directory and hasn't sent a key.
        // At most one directory lookup per refresh (they count against a rate limit).
        var lookedUp = false
        if account != credentials.accountId, knownAccessKey(account) == nil,
           let username = cachedUsername(account) {
            lookedUp = true
            if let resolved = try? await resolveAccount(username: username), resolved != account {
                log.info("directory username now belongs to a different account; using the signed fetch")
            }
        }
        if account != credentials.accountId, let known = knownAccessKey(account),
           let anonymous = try await fetchBundlesAnonymously(account, accessKey: known) {
            bundles = anonymous
        } else if account != credentials.accountId, !lookedUp, let username = cachedUsername(account),
                  (try? await resolveAccount(username: username)) == account,
                  let fresh = knownAccessKey(account),
                  let anonymous = try await fetchBundlesAnonymously(account, accessKey: fresh) {
            // The key was rotated (403): a fresh one from the directory keeps the
            // fetch anonymous. The signed fetch below names us to the relay, so
            // it's only for accounts the directory can't resolve.
            bundles = anonymous
        } else {
            let fetched = try await api.fetchPreKeyBundlesWithAccessKey(account: account)
            bundles = fetched.bundles
            if let accessKey = fetched.accessKey {
                rememberAccessKey(accessKey, for: account)
            }
        }
        devicesServed = !bundles.isEmpty
        var devices: [PeerDevice] = []
        // Trust on first use is per account, not per device: a new device id
        // alone must never approve keys stored earlier (e.g. one a forged
        // incoming message planted for a fake device).
        let firstContact = try account != credentials.accountId
            && acknowledgedIdentities(forPeer: account) == nil
        // A device with a changed key doesn't stop the rest: the removed
        // devices' keys must still be pruned below, or a peer who moved to a
        // new device keeps two keys here (a "conflict" that blocks sending and
        // automatic verification) until they happen to message us.
        var keyChange: Error?
        for bundle in bundles {
            // Our own account's bundles include this device, and processing a
            // session to self throws, which would abort the whole refresh.
            if account == credentials.accountId && bundle.deviceId == credentials.deviceId {
                continue
            }
            let address = try ProtocolAddress(name: account, deviceId: bundle.deviceId)
            if account == credentials.accountId {
                // A device on our account with a different identity key wasn't
                // provisioned by us; never sync to it.
                guard bundle.identityKey == (try engine.identityKey()) else {
                    noteForeignOwnDevice(bundle.deviceId)
                    continue
                }
            } else {
                do {
                    try guardIdentityReplacement(bundle.identityKey, peer: account, address: address)
                } catch let change as SafetyNumberChangedError {
                    keyChange = change
                    continue
                }
            }
            // Always re-process, so a reinstalled peer or corrupt session gets a
            // fresh session even when one exists.
            try engine.processPeerBundle(bundle, from: address)
            devices.append(PeerDevice(id: bundle.deviceId, mailboxId: bundle.mailboxId, registrationId: bundle.registrationId))
        }
        if account != credentials.accountId, !bundles.isEmpty {
            // The relay's current device list, changed keys included. A key
            // left after pruning is still unacknowledged, so sending stays
            // blocked until the directory confirms it or the user accepts it.
            try storage.signalStore.pruneIdentities(address: account,
                                                    keepingDeviceIds: Set(bundles.map(\.deviceId)))
        }
        if let keyChange { throw keyChange }
        try storeKnownDevices(devices, ofPeer: account)
        if !firstContact, devicesServed, keyTransparencyStatus[account] == .signedOut {
            // The directory listed no key for them, yet here are devices: they
            // just signed in again, or the relay is making them up.
            guard await confirmFirstContactKey(peer: account) else {
                throw safetyBlock(.directoryMismatch, peer: account)
            }
        }
        if firstContact {
            // Trusting a key for the first time waits for the key directory, so
            // a fake key the relay hands out is refused before anything is
            // encrypted to it. No answer (offline) still trusts on first use.
            guard await confirmFirstContactKey(peer: account) else {
                throw safetyBlock(.firstContactRefused, peer: account)
            }
            try acknowledgeCurrentIdentity(forPeer: account)
        }
    }

    /// One-time Relay chat notice about a device on our account that doesn't
    /// hold our identity key. It receives none of our messages.
    private func noteForeignOwnDevice(_ deviceId: UInt32) {
        log.warning("own-account device with a foreign identity key; excluded from sync")
        let key = "relay.foreignOwnDevice.\(deviceId)"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let id = ensureRelayAccount()
        guard !id.isEmpty else { return }
        insertRelayMessage(
            "A device on your account (device \(deviceId)) isn't using your account's security key, so it won't receive your messages. If you didn't link it, remove it in Profile → Linked Devices and change your password.",
            conversationId: id)
    }

    private func knownMailboxDevices(ofPeer account: String) async throws -> [PeerDevice] {
        var devices = knownDevices(ofPeer: account)
        if devices.isEmpty || devices.contains(where: { ($0.mailboxId ?? "").isEmpty }) {
            try await refreshSessions(withPeer: account)
            devices = knownDevices(ofPeer: account)
        }
        guard !devices.isEmpty, !devices.contains(where: { ($0.mailboxId ?? "").isEmpty }) else {
            throw RelayAPIError.malformedResponse
        }
        return devices
    }

    private func sendMailboxPayloads(
        _ payloads: [(mailboxId: String, payload: DeviceMessagePayload)],
        clientTimestamp: Int64,
        ephemeral: Bool = false,
        silent: Bool = false,
        noPush: Bool = false
    ) async throws -> SendOutcome {
        guard let socket else { throw RelayWebSocketError.notConnected }
        var missing: [UInt32] = []
        var extra: [UInt32] = []
        var stale: [UInt32] = []
        for entry in payloads {
            let outcome = try await socket.send(
                to: entry.mailboxId,
                messages: [entry.payload],
                clientTimestamp: clientTimestamp,
                ephemeral: ephemeral,
                silent: silent,
                noPush: noPush
            )
            switch outcome {
            case .ok:
                break
            case .mismatchedDevices(let m, let e, let s):
                // Keep going; later devices still need addressing.
                missing.append(contentsOf: m)
                extra.append(contentsOf: e)
                stale.append(contentsOf: s)
            default:
                return outcome
            }
        }
        if missing.isEmpty && extra.isEmpty && stale.isEmpty {
            return .ok(serverTimestamp: 0)
        }
        return .mismatchedDevices(missing: missing, extra: extra, stale: stale)
    }

    /// Forces the next send to re-fetch bundles and rebuild sessions.
    func resetSession(withPeer account: String) {
        try? storage.database.run(
            "DELETE FROM kv WHERE key = ?", [.text("peer-devices:\(account)")]
        )
    }

    // MARK: - Read state

    /// The last page of the few most recently opened chats, so reopening one
    /// shows its messages at once while the fresh copy loads.
    private var recentMessagePages: [String: (messages: [StoredMessage], hasEarlier: Bool)] = [:]
    private var recentMessagePageOrder: [String] = []

    private func rememberMessagePage(_ conversationId: String, _ messages: [StoredMessage], hasEarlier: Bool) {
        recentMessagePages[conversationId] = (messages, hasEarlier)
        recentMessagePageOrder.removeAll { $0 == conversationId }
        recentMessagePageOrder.append(conversationId)
        while recentMessagePageOrder.count > 6 {
            recentMessagePages[recentMessagePageOrder.removeFirst()] = nil
        }
    }

    func forgetMessagePage(_ conversationId: String) {
        recentMessagePages[conversationId] = nil
        recentMessagePageOrder.removeAll { $0 == conversationId }
    }

    func openConversation(_ conversationId: String) {
        activeConversationId = conversationId
        if let peer = conversations.first(where: { $0.id == conversationId && !$0.isGroup })?.peerAccount, !peer.isEmpty {
            Task { await refreshPeerProfile(peer, maxAge: 10 * 60) }
        }
        activeMessageLimit = Self.messagePageSize
        // Not for disappearing chats: messages may have expired since.
        let disappearing = (conversations.first { $0.id == conversationId }?.disappearingSeconds ?? 0) > 0
        if !disappearing, let cached = recentMessagePages[conversationId] {
            activeMessages = cached.messages
            hasEarlierMessages = cached.hasEarlier
            activeMessagesRevision &+= 1
            messagesLoadedConversationId = conversationId
        } else {
            activeMessages = []
            hasEarlierMessages = false
            messagesLoadedConversationId = nil
        }
        cachedActiveGroup = group(for: conversationId)  // avoids per-message DB queries
        refreshActiveMessages(ifShowing: conversationId)
        Task { await markVisibleMessagesRead(in: conversationId) }
        // The official Relay chat and Note to Self have no real peer to poll,
        // pre-warm a session with, or send a profile to.
        let localOnlyPeers: Set<String> = [Self.relayLocalAccount, noteToSelfAccount]
        if let peer = resolvedPeerAccount(for: conversationId), localOnlyPeers.contains(peer) {
            stopPresencePolling()
            return
        }
        if cachedActiveGroup == nil, let peer = resolvedPeerAccount(for: conversationId) {
            startPresencePolling(peer: peer)
        } else {
            stopPresencePolling()
        }
        Task {
            if let group = group(for: conversationId) {
                await distributeProfileToGroupMembersIfNeeded(group: group)
            } else if let peer = resolvedPeerAccount(for: conversationId) {
                // Pre-warm the sealed-send path so the first message doesn't chain
                // a bundle fetch before sending.
                if knownAccessKey(peer) == nil { try? await refreshSessions(withPeer: peer) }
                _ = try? await senderCertificate()
                await sendMyProfileIfNeeded(toPeer: peer)
            }
        }
    }

    func closeConversation(id: String) {
        // SwiftUI fires the new view's onAppear before the old onDisappear.
        guard activeConversationId == id else { return }
        activeConversationId = nil
        activeMessages = []
        messagesLoadedConversationId = nil
        cachedActiveGroup = nil
        clearPeerTyping(for: id)
        stopPresencePolling()
    }

    // MARK: - Presence

    // Intentionally a no-op: polling the relay for presence would tell it whose
    // status we watch.
    private func startPresencePolling(peer: String) {}
    private func stopPresencePolling() {}

    private func postMentionNotification(body: String, senderAccount: String, conversationId: String) {
        // The same rules as the notification extension: nothing for a hidden
        // chat or a request, and no text where previews are off, a Face ID
        // lock is set or messages disappear.
        guard !PanicModeManager.shared.isHidden(conversationId),
              let conv = conversations.first(where: { $0.id == conversationId }), !conv.isRequest
        else { return }
        let content = UNMutableNotificationContent()
        let preview = NotificationPreviewSetting.current
        let textAllowed = preview.showsContent && !conv.hidePreviews && !conv.requireBiometricChat && conv.disappearingSeconds == 0
        content.title = "You were mentioned"
        content.body = textAllowed ? Spoilers.redact(body)
            : (preview.showsSenderName ? "by \(displayName(forAccount: senderAccount))" : "")
        content.sound = .default
        let id = "mention-\(senderAccount)-\(Int64(Date().timeIntervalSince1970 * 1000))"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id, content: content, trigger: nil)
        )
    }

    private func markVisibleMessagesRead(in conversationId: String) async {
        guard let messages = try? storage.messages.messages(in: conversationId) else { return }
        let unread = messages.filter { !$0.isOutgoing && $0.status == .received }
        // Mark read locally first and unconditionally. The badge uses read_at,
        // which can disagree with per-message status, and a slow or interrupted
        // receipt send must not leave the chat unread.
        for message in unread {
            try? storage.messages.updateStatus(messageId: message.id, status: .read)
        }
        try? storage.messages.markConversationRead(conversationId)
        refreshConversations()

        // System lines and the Relay chat have nobody to receipt.
        let receiptable = unread.filter { $0.senderAccount != Self.systemSender }
        let peer = try? peerAccount(for: conversationId)
        let hasRealPeer = peer != Self.relayLocalAccount && peer != noteToSelfAccount
        // Our other devices mark the chat read too, whatever the receipt setting.
        if hasRealPeer, let upTo = unread.map(\.timestamp).max() {
            var sync = Relay_Content_Content()
            sync.receipt.type = .read
            sync.receipt.messageTimestamps = [upTo]
            if let group = group(for: conversationId) {
                sync.groupID = group.id
                await sendSyncToOwnDevices(content: sync, peer: group.id, timestamp: Int64(Date().timeIntervalSince1970 * 1000))
            } else if let peer {
                await sendSyncToOwnDevices(content: sync, peer: peer, timestamp: Int64(Date().timeIntervalSince1970 * 1000))
            }
        }
        guard sendReadReceipts, hasRealPeer, !receiptable.isEmpty else { return }
        if let group = group(for: conversationId) {
            let byAuthor = Dictionary(grouping: receiptable) { $0.senderAccount ?? "" }
            for (author, msgs) in byAuthor where !author.isEmpty && author != credentials.accountId {
                await sendReceipt(.read, timestamps: msgs.map(\.timestamp), toPeer: author, groupId: group.id)
            }
        } else if let peer {
            await sendReceipt(.read, timestamps: receiptable.map(\.timestamp), toPeer: peer)
        }
    }

    /// Messages the NSE stored while backgrounded are now on screen.
    func markActiveConversationReadOnForeground() {
        guard let conversationId = activeConversationId else { return }
        // The notification extension stored messages while we were in the
        // background; nothing else reloads the open chat from the database.
        reloadActiveConversation()
        Task { await markVisibleMessagesRead(in: conversationId) }
    }

    /// Re-reads the open chat and the chat list from the database.
    func reloadActiveConversation() {
        refreshConversations()
        if let conversationId = activeConversationId { refreshActiveMessages(ifShowing: conversationId) }
    }

    func markConversationRead(_ conversationId: String) {
        do {
            try storage.messages.markConversationRead(conversationId)
            refreshConversations()
        } catch {
            log.error("mark conversation read failed: \(error)")
        }
    }

    func markConversationUnread(_ conversationId: String) {
        do {
            try storage.messages.markConversationUnread(conversationId)
            refreshConversations()
        } catch {
            log.error("mark conversation unread failed: \(error)")
        }
    }

    func setConversationPinned(_ conversationId: String, pinned: Bool) {
        do {
            try storage.messages.setConversationPinned(conversationId, pinned: pinned)
            refreshConversations()
        } catch {
            log.error("set pinned failed: \(error)")
        }
    }

    func setConversationLabel(_ conversationId: String, label: String?) {
        try? storage.messages.setConversationLabel(conversationId, label: label)
        refreshConversations()
    }

    func isConversationMuted(_ id: String) -> Bool {
        guard let expiry = muteExpiries[id] else { return false }
        if expiry == Int64.max { return true }
        return expiry > Int64(Date().timeIntervalSince1970 * 1000)
    }

    // seconds: 0 = unmute, -1 = forever, >0 = duration from now
    func setConversationMuted(_ id: String, muted: Bool) {
        setMuteDuration(id, seconds: muted ? -1 : 0)
    }

    func setMuteDuration(_ id: String, seconds: Int64) {
        if seconds == 0 {
            muteExpiries.removeValue(forKey: id)
        } else if seconds < 0 {
            muteExpiries[id] = Int64.max
        } else {
            muteExpiries[id] = Int64(Date().timeIntervalSince1970 * 1000) + seconds * 1000
        }
        saveMuteExpiries()
    }

    func muteLabel(for id: String) -> String {
        guard let expiry = muteExpiries[id] else { return "Mute" }
        if expiry == Int64.max { return "Muted (forever)" }
        let remaining = expiry - Int64(Date().timeIntervalSince1970 * 1000)
        guard remaining > 0 else { return "Mute" }
        let hours = remaining / 3_600_000
        if hours < 1 { return "Muted (<1h)" }
        if hours < 24 { return "Muted (\(hours)h)" }
        return "Muted (\(hours / 24)d)"
    }

    private func loadMuteExpiries() {
        let ud = UserDefaults(suiteName: AppModel.appGroupId)
        // Migrate the old boolean mute set to forever entries.
        if let old = ud?.stringArray(forKey: "relay.mutedConversationIds"), !old.isEmpty {
            for id in old { muteExpiries[id] = Int64.max }
            ud?.removeObject(forKey: "relay.mutedConversationIds")
            saveMuteExpiries()
            return
        }
        if let data = ud?.data(forKey: "relay.muteExpiries"),
           let decoded = try? JSONDecoder().decode([String: Int64].self, from: data) {
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            muteExpiries = decoded.filter { $0.value == Int64.max || $0.value > now }
        }
    }

    private func saveMuteExpiries() {
        if let data = try? JSONEncoder().encode(muteExpiries) {
            UserDefaults(suiteName: AppModel.appGroupId)?.set(data, forKey: "relay.muteExpiries")
        }
    }

    var sendReadReceipts: Bool {
        get { UserDefaults.standard.object(forKey: "relay.sendReadReceipts") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "relay.sendReadReceipts") }
    }

    var hideLastSeen: Bool {
        get { UserDefaults.standard.bool(forKey: "relay.hideLastSeen") }
        set { UserDefaults.standard.set(newValue, forKey: "relay.hideLastSeen") }
    }

    /// Holds outbound messages for a short random delay so observers can't tie
    /// a send to the moment the user tapped Send.
    var sendJitterEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "relay.sendJitter") }
        set { UserDefaults.standard.set(newValue, forKey: "relay.sendJitter") }
    }

    /// Sends via the unauthenticated `/v1/messages/sealed` endpoint; the sender
    /// identity travels inside the encrypted blob with a relay-minted certificate.
    var sealedSenderEnabled: Bool {
        // Mandatory and not user-configurable.
        get { true }
        set { }
    }

    /// Ciphertext-in-push. On by default: the relay embeds the encrypted
    /// envelope so the notification shows without a fetch. Off, pushes are a
    /// content-free wake. Mirrored to the server per device.
    var pushIncludeContent: Bool {
        get { UserDefaults.standard.object(forKey: "relay.pushIncludeContent") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "relay.pushIncludeContent")
            Task { try? await self.api.setPushIncludeContent(newValue) }
        }
    }

    /// Call after a username change: the certificate carries the username.
    func invalidateSenderCertificate() {
        cachedSenderCert = nil
        saveSenderCertificate(nil)
    }

    private func senderCertificate() async throws -> Data {
        // Renewed daily, though it lasts a week, so a phone that loses its
        // connection can go on texting over Bluetooth for days.
        if let saved = savedSenderCertificate() {
            if saved.renewAfter > Date() { return saved.data }
            // Still good: use it if a new one can't be had right now.
            guard nearby.hasServer, let fetched = try? await api.deliveryCertificate() else { return saved.data }
            saveSenderCertificate(fetched)
            return fetched.certificate
        }
        let fetched = try await api.deliveryCertificate()
        saveSenderCertificate(fetched)
        return fetched.certificate
    }

    /// Up to ~5s when send jitter is enabled.
    private func applySendJitter() async {
        guard sendJitterEnabled else { return }
        let delayMs = UInt64.random(in: 500...5000)
        try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
    }

    func starMessage(_ messageId: String, starred: Bool, in conversationId: String) {
        do {
            try storage.messages.setMessageStarred(id: messageId, starred: starred)
            refreshActiveMessages(ifShowing: conversationId)
        } catch {
            log.error("star message failed: \(error)")
        }
    }

    func starredMessages(for conversationId: String) -> [StoredMessage] {
        (try? storage.messages.starredMessages(in: conversationId)) ?? []
    }

    func deleteConversation(_ conversationId: String) {
        if activeConversationId == conversationId { closeConversation(id: conversationId) }
        forgetMessagePage(conversationId)
        LocationShareManager.shared.stop(in: conversationId)
        // Its own theme (and wallpaper photo) goes with it.
        ChatAppearance.app?.removeTheme(forChat: conversationId)
        do {
            try storage.messages.deleteConversation(id: conversationId)
            sweepAttachmentFiles()
            refreshConversations()
        } catch {
            log.error("delete conversation failed: \(error)")
        }
    }

    func setDisappearingSeconds(_ conversationId: String, seconds: Int64) {
        let previous = conversations.first(where: { $0.id == conversationId })?.disappearingSeconds ?? 0
        do {
            try storage.messages.setDisappearingSeconds(conversationId, seconds: seconds)
            if seconds != previous {
                // The timer travels with each message, so note the change in the thread.
                let text = seconds == 0
                    ? "You turned off disappearing messages"
                    : "You set disappearing messages to \(Self.durationLabel(seconds))"
                insertSystemLine(text, conversationId: conversationId)
            }
            refreshConversations()
        } catch {
            log.error("set disappearing messages failed: \(error)")
        }
    }

    private static func durationLabel(_ seconds: Int64) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.weekOfMonth, .day, .hour, .minute, .second]
        return formatter.string(from: TimeInterval(seconds)) ?? "\(seconds) seconds"
    }

    func setConversationPrivacy(
        _ conversationId: String,
        mediaRequiresBiometric: Bool,
        requireBiometricChat: Bool,
        hidePreviews: Bool
    ) {
        do {
            try storage.messages.setConversationPrivacy(
                conversationId,
                mediaRequiresBiometric: mediaRequiresBiometric,
                requireBiometricChat: requireBiometricChat,
                hidePreviews: hidePreviews
            )
            refreshConversations()
        } catch {
            log.error("set conversation privacy failed: \(error)")
        }
    }

    // MARK: - Screenshot protection

    /// Groups use the admin-set flag; DMs hide if either side asks to.
    func effectiveScreenHidden(_ conversationId: String) -> Bool {
        if let group = group(for: conversationId) { return group.screenSecurity }
        guard let conv = conversations.first(where: { $0.id == conversationId }) else { return true }
        if conv.peerAccount == noteToSelfAccount || isRelayOfficial(conv.peerAccount) { return false }
        return conv.screenSecurity || conv.peerScreenSecurity
    }

    func myScreenSecurityPref(_ conversationId: String) -> Bool {
        conversations.first { $0.id == conversationId }?.screenSecurity ?? true
    }

    /// Synced to the peer so both sides agree on the effective state.
    func setScreenSecurity(_ enabled: Bool, conversationId: String) {
        guard let conv = conversations.first(where: { $0.id == conversationId }), !conv.isGroup else { return }
        try? storage.messages.setConversationScreenSecurity(conversationId, enabled: enabled)
        refreshConversations()
        let peer = conv.peerAccount
        guard !peer.isEmpty else { return }
        Task {
            var content = Relay_Content_Content()
            content.screenSecurityUpdate.enabled = enabled
            content.screenSecurityUpdate.timestamp = Int64(Date().timeIntervalSince1970 * 1000)
            content.senderAccountID = credentials.accountId
            content.senderDeviceID = credentials.deviceId
            if let data = try? content.serializedData() {
                try? await sendContent(data, toPeer: peer, clientTimestamp: Int64(Date().timeIntervalSince1970 * 1000),
                                       wake: false)
            }
        }
    }

    /// Admin-only.
    func setGroupScreenSecurity(_ enabled: Bool, conversationId: String) async throws {
        guard let group = group(for: conversationId) else { throw GroupError.notFound }
        try requireGroupAdmin(group)
        try storage.messages.setGroupScreenSecurity(id: group.id, enabled: enabled)
        guard let grp = try? storage.messages.group(id: group.id) else { return }
        var update = Relay_Content_GroupUpdate()
        update.action = .setScreenSecurity
        update.screenSecurity = enabled
        await sendGroupUpdateCustom(update, group: grp)
        let line = enabled ? "You turned on screenshot protection" : "You turned off screenshot protection"
        insertSystemLine(line, inGroup: group.id)
        refreshConversations()
    }

    /// Sent regardless of the hide setting.
    func sendScreenshotAlert(conversationId: String) {
        guard let conv = conversations.first(where: { $0.id == conversationId }) else { return }
        if conv.peerAccount == noteToSelfAccount || conv.peerAccount == Self.relayLocalAccount { return }
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        var content = Relay_Content_Content()
        content.screenshot.timestamp = ts
        content.senderAccountID = credentials.accountId
        content.senderDeviceID = credentials.deviceId

        let recipients: [String]
        if let group = group(for: conversationId) {
            content.groupID = group.id
            recipients = group.members.filter { $0 != credentials.accountId && !isBlocked($0) }
        } else {
            recipients = conv.peerAccount.isEmpty || isBlocked(conv.peerAccount) ? [] : [conv.peerAccount]
        }
        guard let data = try? content.serializedData() else { return }
        Task {
            for peer in recipients {
                try? await sendContent(data, toPeer: peer, clientTimestamp: ts, wake: false)
            }
        }
        insertSystemLine("You took a screenshot", conversationId: conversationId)
    }

    func setNotificationSound(_ conversationId: String, sound: String?) {
        try? storage.messages.setNotificationSound(conversationId, sound: sound)
        refreshConversations()
    }

    func notificationSound(for conversationId: String) -> String? {
        conversations.first { $0.id == conversationId }?.notificationSound
    }

    func isScreenSecure(_ conversationId: String) -> Bool {
        conversations.first { $0.id == conversationId }?.screenSecurity ?? false
    }

    func deleteViewOnceAttachment(_ attachment: StoredAttachment, in conversationId: String) {
        attachmentStore.delete(attachment.id)
        // Dropping the row discards the pointer and key, so the blob can't be
        // re-fetched and the bubble shows "Opened".
        try? storage.database.run("DELETE FROM attachments WHERE id = ?", [.text(attachment.id)])
        refreshActiveMessages(ifShowing: conversationId)
    }

    func setConversationArchived(_ conversationId: String, archived: Bool) {
        do {
            try storage.messages.setConversationArchived(conversationId, archived: archived)
            refreshConversations()
        } catch {
            log.error("set archived failed: \(error)")
        }
    }


    // MARK: - Pinned messages

    func pinMessage(_ messageId: String, pinned: Bool, in conversationId: String) {
        do {
            try storage.messages.setMessagePinned(id: messageId, pinned: pinned)
            refreshConversations()
            refreshActiveMessages(ifShowing: conversationId)
        } catch {
            log.error("pin message failed: \(error)")
        }
    }

    func pinnedMessage(for conversationId: String) -> StoredMessage? {
        try? storage.messages.pinnedMessage(in: conversationId)
    }

    // MARK: - Block list

    func isBlocked(_ account: String) -> Bool {
        blockedAccounts.contains(account)
    }

    /// For ConversationListView's multi-select toolbar.
    func bulkArchive(_ ids: Set<String>) {
        for id in ids { try? storage.messages.setConversationArchived(id, archived: true) }
        refreshConversations()
    }

    func bulkDelete(_ ids: Set<String>) {
        // The same path as one delete: stop live location, close the chat and
        // remove the cached attachment files too.
        for id in ids { deleteConversation(id) }
    }

    func bulkMarkRead(_ ids: Set<String>) {
        for id in ids { try? storage.messages.markConversationRead(id) }
        refreshConversations()
    }

    func bulkMute(_ ids: Set<String>) {
        for id in ids { muteExpiries[id] = Int64.max }
        saveMuteExpiries()
    }

    func blockAccount(_ account: String) {
        if let convId = conversations.first(where: { !$0.isGroup && $0.peerAccount == account })?.id {
            LocationShareManager.shared.stop(in: convId)
        }
        blockedAccounts.insert(account)
        saveBlockedAccounts()
        try? storage.deliveryQueue.removeAll(for: account)
        nearby.contactsChanged()
        refreshConversations()
        // A new profile key for everyone else, so they stop seeing updates.
        Task { await rotateMyProfileKey() }
    }

    func unblockAccount(_ account: String) {
        blockedAccounts.remove(account)
        saveBlockedAccounts()
        refreshConversations()
        // They get our current profile (and key) again.
        distributeProfileUpdate()
    }

    private func loadBlockedAccounts() {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = 'relay.blockedAccounts'"
        ).first?.first?.data) ?? nil,
              let list = try? JSONDecoder().decode([String].self, from: data)
        else { return }
        blockedAccounts = Set(list)
    }

    private func saveBlockedAccounts() {
        guard let data = try? JSONEncoder().encode(Array(blockedAccounts)) else { return }
        try? storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES ('relay.blockedAccounts', ?)",
            [.blob(data)]
        )
    }

    // MARK: - Note to Self

    @discardableResult
    func ensureNoteToSelf() async -> String {
        guard let me = username else { return "" }
        return (try? await startConversation(username: me)) ?? ""
    }

    // MARK: - Official Relay account

    /// The official Relay chat, made if needed. Posts a welcome on first
    /// creation. Once the Relay Team account exists, the local chat moves to
    /// it, notices included, and can be replied to.
    @discardableResult
    func ensureRelayAccount() -> String {
        if relayTeamChat {
            _ = try? storage.messages.rekeyConversation(fromPeer: Self.relayLocalAccount, toPeer: relayOfficialAccount)
        }
        guard let id = try? storage.messages.conversation(
            withPeer: relayOfficialAccount, username: Self.relayOfficialUsername
        ) else { return "" }
        if relayTeamChat {
            try? storage.messages.setConversationAccepted(id, accepted: true)
            if !UserDefaults.standard.bool(forKey: "relay.official.teamIntro") {
                UserDefaults.standard.set(true, forKey: "relay.official.teamIntro")
                UserDefaults.standard.set(true, forKey: "relay.official.welcomed")
                insertRelayMessage(
                    "You can now message the Relay team here. Ask a question, follow up on a report, or tell us something's wrong. Messages in this chat are end-to-end encrypted like any other chat, and only the Relay team can read them. The ✓ means it's really Relay: no other account can show it.",
                    conversationId: id)
            }
        } else if let existing = try? allMessages(in: id) {
            // The local Relay chat holds only Relay notices; strip stray system lines.
            for m in existing where m.senderAccount == Self.systemSender {
                try? storage.messages.deleteMessage(id: m.id)
            }
        }
        if !UserDefaults.standard.bool(forKey: "relay.official.welcomed") {
            UserDefaults.standard.set(true, forKey: "relay.official.welcomed")
            insertRelayMessage(
                "Welcome to Relay 👋\n\nI'll let you know about important account activity here — new devices, sign-ins, username changes, account recovery and backups. You can't reply to this chat.",
                conversationId: id)
        }
        // Undo a legacy auto-pin once; after that pinning is the user's choice.
        if UserDefaults.standard.bool(forKey: "relay.official.pinned"),
           !UserDefaults.standard.bool(forKey: "relay.official.autoPinUndone") {
            UserDefaults.standard.set(true, forKey: "relay.official.autoPinUndone")
            setConversationPinned(id, pinned: false)
        }
        refreshConversations()
        refreshActiveMessages(ifShowing: id)
        return id
    }

    func postRelayNotice(_ text: String) {
        let id = ensureRelayAccount()
        guard !id.isEmpty else { return }
        insertRelayMessage(text, conversationId: id)
    }

    /// Removes a notice that no longer applies (it asked for something that
    /// has since been done), so the Relay chat doesn't keep nagging.
    func retractRelayNotice(_ text: String) {
        guard let id = try? storage.messages.conversation(
            withPeer: relayOfficialAccount, username: Self.relayOfficialUsername
        ), let messages = try? allMessages(in: id) else { return }
        let stale = messages.filter { $0.senderAccount == relayOfficialAccount && $0.body == text }
        guard !stale.isEmpty else { return }
        for m in stale { try? storage.messages.deleteMessage(id: m.id) }
        refreshConversations()
        refreshActiveMessages(ifShowing: id)
    }

    private func insertRelayMessage(_ text: String, conversationId: String) {
        _ = try? storage.messages.insertMessage(
            id: UUID().uuidString, conversationId: conversationId, isOutgoing: false,
            body: text, timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            status: .received, senderAccount: relayOfficialAccount
        )
        refreshConversations()
        refreshActiveMessages(ifShowing: conversationId)
    }

    /// Every match in one chat, oldest first (the whole chat, not just the
    /// loaded page).
    func searchMessages(query: String, in conversationId: String) -> [MessageStore.SearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return ((try? storage.messages.searchMessages(query: trimmed, conversationId: conversationId, limit: 500)) ?? [])
            .filter { !$0.body.hasPrefix(Self.viewOncePrefix) }
            .reversed()
    }

    func searchMessages(query: String) -> [MessageStore.SearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return (try? storage.messages.searchMessages(query: trimmed)) ?? []
    }

    // MARK: - Group receipt display

    /// Read when every other member has read it, delivered when all have
    /// received it, otherwise the message's own status.
    func groupAggregateStatus(for message: StoredMessage, in conversationId: String) -> MessageStatus {
        // Cached group avoids DB queries per message during render.
        guard message.isOutgoing, let group = cachedActiveGroup ?? group(for: conversationId)
        else { return message.status }
        let recipients = group.members.filter { $0 != credentials.accountId }
        guard !recipients.isEmpty else { return message.status }
        let receipts = (try? storage.messages.groupReceipts(
            conversationId: conversationId, messageTimestamp: message.timestamp)) ?? [:]
        let read = recipients.filter { receipts[$0] == .read }.count
        let delivered = recipients.filter { receipts[$0] == .read || receipts[$0] == .delivered }.count
        if read == recipients.count { return .read }
        if delivered == recipients.count { return .delivered }
        return message.status
    }

    /// For the info sheet, sorted read-first.
    /// One group member's state for a message we sent, for message info.
    struct MemberReceipt: Identifiable {
        let account: String
        let name: String
        let avatar: Data?
        let status: MessageStatus?   // nil: not delivered yet
        let at: Date?                // when read, or else when delivered
        var id: String { account }
    }

    func groupReceipts(for message: StoredMessage, in conversationId: String) -> [MemberReceipt] {
        guard let group = group(for: conversationId) else { return [] }
        let receipts = (try? storage.messages.groupReceiptDetails(
            conversationId: conversationId, messageTimestamp: message.timestamp)) ?? [:]
        return group.members.filter { $0 != credentials.accountId }.map { account in
            let receipt = receipts[account]
            let ms = receipt?.readAt ?? receipt?.deliveredAt
            return MemberReceipt(
                account: account, name: displayName(forAccount: account),
                avatar: peerAvatarData(forAccount: account), status: receipt?.status,
                at: ms.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            )
        }
        .sorted { ($0.at ?? .distantFuture, $0.name) < ($1.at ?? .distantFuture, $1.name) }
    }

    /// When a 1:1 message we sent was delivered and read.
    func receiptTimes(for message: StoredMessage) -> (delivered: Date?, read: Date?) {
        guard let times = try? storage.messages.receiptTimes(messageId: message.id) else { return (nil, nil) }
        func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
        return (date(times.deliveredAt), date(times.readAt))
    }

    // MARK: - Safety-number verification

    struct SafetyNumberChangedError: Error, CustomStringConvertible {
        /// Why sending stopped. Logged, so the debug log says which check fired.
        enum Reason: String {
            /// A device presented an identity this account never used.
            case newIdentity = "new identity on a device"
            /// An identity changed since the user last accepted or verified one.
            case notAccepted = "change not accepted yet"
            /// The key directory lists a different identity, and they weren't
            /// verified in person.
            case directoryMismatch = "directory mismatch"
            /// First contact: the directory still contradicted their identity
            /// after the publishing delay.
            case firstContactRefused = "first contact refused by directory"
        }

        let peer: String
        let reason: Reason

        var description: String {
            "SafetyNumberChangedError(\(reason.rawValue), \(DebugLog.shared.tag(peer: peer)))"
        }
    }

    /// One line describing what the safety-number checks see for `peer`: each
    /// device's identity tag, which tags are accepted, the verification state
    /// and the directory result. Tags only, for the debug log.
    func safetyNumberSummary(peer: String) -> String {
        let identities = (try? storage.signalStore.identitiesByDevice(address: peer)) ?? []
        let devices = identities.map { "\($0.deviceId):\(DebugLog.shared.tag(key: $0.key))" }
        let accepted = ((try? acknowledgedIdentities(forPeer: peer)) ?? nil)
            .map { $0.map { DebugLog.shared.tag(key: $0) }.sorted().joined(separator: ",") } ?? "none"
        let state = (try? storage.signalStore.verificationState(address: peer)).map { String(describing: $0) } ?? "unknown"
        let directory = keyTransparencyStatus[peer].map { String(describing: $0) } ?? "unchecked"
        let distinct = Set(identities.map(\.key)).count
        return "\(DebugLog.shared.tag(peer: peer)) devices [\(devices.joined(separator: " "))] distinct \(distinct); accepted [\(accepted)]; state \(state); directory \(directory)"
    }

    struct PeerVerification {
        let safetyNumber: SafetyNumber
        let state: VerificationState
        /// The peer's devices present different identity keys. The safety number
        /// covers only one, so verification is refused.
        var hasConflictingKeys = false
        /// What the relay's key directory says about their key, once checked.
        var transparency: TransparencyStatus?

        /// Verified without anyone comparing numbers: their key is the one
        /// everyone else is shown.
        var isVerifiedAutomatically: Bool { state == .unverified && transparency == .verified }
        /// Verified either way.
        var isVerified: Bool { state == .verified || isVerifiedAutomatically }
    }

    /// Logs why sending to `peer` stopped, with what the checks see, and
    /// returns the error to throw.
    private func safetyBlock(_ reason: SafetyNumberChangedError.Reason, peer: String,
                             detail: String = "") -> SafetyNumberChangedError {
        safetyLog.warning("blocked (\(reason.rawValue))\(detail): \(safetyNumberSummary(peer: peer))")
        return SafetyNumberChangedError(peer: peer, reason: reason)
    }

    /// True, and logged, when `action` has to wait because `peer`'s devices
    /// present different identities.
    private func refusedWhileDevicesDisagree(_ action: String, peer: String) -> Bool {
        guard hasConflictingIdentityKeys(peer) else { return false }
        safetyLog.warning("\(action) refused, devices disagree: \(safetyNumberSummary(peer: peer))")
        return true
    }

    private func hasConflictingIdentityKeys(_ peer: String) -> Bool {
        ((try? storage.signalStore.identityKeys(address: peer).count) ?? 0) > 1
    }

    /// The account whose safety number a 1:1 conversation verifies.
    func verificationPeer(for conversationId: String) -> String? {
        resolvedPeerAccount(for: conversationId)
    }

    /// Nil until a session/identity exists.
    func peerVerification(for conversationId: String) -> PeerVerification? {
        resolvedPeerAccount(for: conversationId).flatMap { peerVerification(forPeer: $0) }
    }

    /// Group members (other than us) whose safety number changed and isn't
    /// acknowledged yet. Group sends fail closed while this is non-empty.
    func groupMembersWithChangedSafetyNumbers(_ conversationId: String) -> [String] {
        guard let group = group(for: conversationId) else { return [] }
        return group.members.filter { member in
            member != credentials.accountId && hasUnacknowledgedSafetyNumberChange(member)
        }
        .sorted { displayName(forAccount: $0).localizedCaseInsensitiveCompare(displayName(forAccount: $1)) == .orderedAscending }
    }

    /// What peerVerification reports as `.changed`, without computing the
    /// safety number (cheap enough to run for every group member).
    func hasUnacknowledgedSafetyNumberChange(_ peer: String) -> Bool {
        if hasConflictingIdentityKeys(peer) { return true }
        if keyTransparencyStatus[peer] == .mismatch { return true }
        switch try? storage.signalStore.verificationState(address: peer) {
        case .changed: return true
        case .unverified: return (try? isIdentityChangeAwaitingAcknowledgement(forPeer: peer)) == true
        default: return false
        }
    }

    /// Nil until a session/identity exists.
    func peerVerification(forPeer peer: String) -> PeerVerification? {
        do {
            guard let deviceId = try storage.signalStore.newestIdentityDeviceId(address: peer),
                  let safetyNumber = try engine.safetyNumber(withPeer: peer, deviceId: deviceId) else { return nil }
            var state = try storage.signalStore.verificationState(address: peer)
            if state == .unverified, try isIdentityChangeAwaitingAcknowledgement(forPeer: peer) {
                state = .changed
            }
            let conflicting = hasConflictingIdentityKeys(peer)
            if conflicting { state = .changed }
            let transparency = keyTransparencyStatus[peer]
            if transparency == .mismatch { state = .changed }
            return PeerVerification(safetyNumber: safetyNumber, state: state, hasConflictingKeys: conflicting,
                                    transparency: transparency)
        } catch {
            log.error("safety number failed: \(error)")
            return nil
        }
    }

    /// Clearing also dismisses a pending safety-number-changed warning.
    func setVerified(_ verified: Bool, conversationId: String) {
        guard let peer = resolvedPeerAccount(for: conversationId) else { return }
        setVerified(verified, peer: peer)
    }

    func setVerified(_ verified: Bool, peer: String) {
        // Would also approve devices the safety number doesn't cover.
        if verified, refusedWhileDevicesDisagree("mark verified", peer: peer) { return }
        do {
            try storage.signalStore.setVerified(verified, address: peer)
            if verified {
                try acknowledgeCurrentIdentity(forPeer: peer)
            }
            safetyLog.notice("user marked \(verified ? "verified" : "not verified"): \(safetyNumberSummary(peer: peer))")
            refreshConversations()
        } catch {
            log.error("setVerified failed: \(error)")
        }
    }

    /// "Accept New Safety Number": the user saw the change and carries on.
    /// Not a verification: a contact verified in person drops back to
    /// unverified, and no badge is shown. Refused while their devices disagree.
    func acceptSafetyNumberChange(peer: String) {
        guard !refusedWhileDevicesDisagree("accept", peer: peer) else { return }
        do {
            if try storage.signalStore.verificationState(address: peer) != .unverified {
                try storage.signalStore.setVerified(false, address: peer)
            }
            try acknowledgeCurrentIdentity(forPeer: peer)
            safetyLog.notice("user accepted new safety number: \(safetyNumberSummary(peer: peer))")
            refreshConversations()
        } catch {
            log.error("accept safety number failed: \(error)")
        }
    }

    /// When a peer's removed devices still have stored keys (which makes the
    /// safety number look conflicting), re-fetches their current devices so the
    /// stale keys are dropped.
    func refreshPeerIdentitiesIfConflicting(peer: String) async {
        guard hasConflictingIdentityKeys(peer) else { return }
        safetyLog.notice("check again: before \(safetyNumberSummary(peer: peer))")
        do {
            try await refreshSessions(withPeer: peer)
        } catch {
            safetyLog.warning("check again: refresh failed: \(error)")
        }
        safetyLog.notice("check again: after \(safetyNumberSummary(peer: peer))")
        refreshConversations()
    }

    /// Marks the peer verified if the scanned encoding matches.
    func verifyScanned(_ encoding: Data, peer: String) -> Bool {
        guard !refusedWhileDevicesDisagree("scan", peer: peer) else { return false }
        do {
            guard let deviceId = try storage.signalStore.newestIdentityDeviceId(address: peer) else { return false }
            let matches = try engine.verifyScannedSafetyNumber(encoding, withPeer: peer, deviceId: deviceId)
            safetyLog.notice("scanned code \(matches ? "matches" : "does not match") (device \(deviceId)): \(safetyNumberSummary(peer: peer))")
            if matches {
                try storage.signalStore.setVerified(true, address: peer)
                try acknowledgeCurrentIdentity(forPeer: peer)
                refreshConversations()
            }
            return matches
        } catch {
            log.error("verifyScanned failed: \(error)")
            return false
        }
    }

    private func resolvedPeerAccount(for conversationId: String) -> String? {
        (try? peerAccount(for: conversationId)).flatMap { $0 }
    }

    func clearBlockedSafetyWarning() {
        blockedSafetyWarningConversationId = nil
    }

    private static func identityAcknowledgementKey(forPeer peer: String) -> String {
        IdentityAcknowledgement.key(forPeer: peer)
    }

    private func guardIdentityReplacement(_ identityData: Data, peer: String, address: ProtocolAddress) throws {
        let incomingIdentity = try IdentityKey(bytes: identityData)
        // Trusted: the same key for a known device, or for a new device one of
        // the keys this account already uses. Anything else, including a new
        // device with a new key (what a compromised relay would inject), is a
        // safety-number change.
        guard try !storage.signalStore.isTrustedIdentity(
            incomingIdentity, for: address, direction: .sending, context: NullContext()
        ) else { return }

        _ = try storage.signalStore.saveIdentity(incomingIdentity, for: address, context: NullContext())
        refreshConversations()
        throw safetyBlock(.newIdentity, peer: peer, detail: " on device \(address.deviceId)")
    }

    func requireAcknowledgedIdentity(forPeer peer: String) throws {
        if try isIdentityChangeAwaitingAcknowledgement(forPeer: peer) {
            throw safetyBlock(.notAccepted, peer: peer)
        }
        // The key directory contradicts the key we'd encrypt to: refuse unless
        // the safety number was compared in person.
        if keyTransparencyStatus[peer] == .mismatch,
           (try? storage.signalStore.verificationState(address: peer)) != .verified {
            throw safetyBlock(.directoryMismatch, peer: peer)
        }
    }

    /// True if any of the peer's identity keys is unacknowledged (a changed key
    /// or an unexpected device).
    private func isIdentityChangeAwaitingAcknowledgement(forPeer peer: String) throws -> Bool {
        let current = Set(try storage.signalStore.identityKeys(address: peer))
        guard !current.isEmpty else { return false }
        guard let acknowledged = try acknowledgedIdentities(forPeer: peer) else {
            // TOFU on first contact.
            try acknowledgeIdentities(current, forPeer: peer)
            safetyLog.info("accepted on first contact: \(safetyNumberSummary(peer: peer))")
            return false
        }
        return !current.isSubset(of: acknowledged)
    }

    private func acknowledgeCurrentIdentity(forPeer peer: String) throws {
        let current = Set(try storage.signalStore.identityKeys(address: peer))
        guard !current.isEmpty else { return }
        try acknowledgeIdentities(current, forPeer: peer)
        // Messages held for them can go now (accepted, scanned, or confirmed
        // by the key directory).
        if waitingSends().contains(where: { $0.peer == peer }) {
            Task { await self.resendWaitingSends(peer: peer, force: true) }
        }
        identityAcknowledged(peer: peer)
    }

    /// A contact's changed key was accepted or confirmed: what was held for
    /// them can go, and Bluetooth may be used with them again.
    private func identityAcknowledged(peer: String) {
        nearby.contactsChanged()
        Task { await sendQueued(to: peer) }
    }

    /// Settles changed keys while there's a connection, for the most recent
    /// chats: drops keys of devices they no longer have, and asks the directory
    /// about the new one. The same checks opening the chat makes. Without this,
    /// a contact who signed in again can't be texted over Bluetooth until
    /// their chat has been open online. Nothing is accepted that the directory
    /// doesn't confirm.
    private func settleChangedKeys() async {
        let peers = conversations.filter { !$0.isGroup && !$0.isRequest && !isBlocked($0.peerAccount) }
            .prefix(30).map(\.peerAccount)
            .filter { $0 != credentials.accountId && $0 != noteToSelfAccount && !isRelayOfficial($0) }
            .filter { hasUnacknowledgedSafetyNumberChange($0) }
        for peer in peers.prefix(10) where Date().timeIntervalSince(keysSettledAt[peer] ?? .distantPast) > 3600 {
            guard !isStopped, nearby.hasServer else { return }
            keysSettledAt[peer] = Date()
            await refreshPeerIdentitiesIfConflicting(peer: peer)
            await refreshTransparency(peer: peer)
        }
    }

    /// The key directory just confirmed `key` as `peer`'s published key. If
    /// that's their only key and a change to it is still waiting to be
    /// acknowledged, acknowledge it: everyone else is shown the same key, which
    /// is what automatic verification means. Not for a contact verified in
    /// person (`.changed`): a key they compared by hand changing still needs
    /// comparing again. Returns whether a warning was cleared.
    @discardableResult
    func acknowledgeIdentityConfirmedByDirectory(peer: String, key: Data) -> Bool {
        do {
            let current = Set(try storage.signalStore.identityKeys(address: peer))
            guard current == [key],
                  try storage.signalStore.verificationState(address: peer) == .unverified,
                  try isIdentityChangeAwaitingAcknowledgement(forPeer: peer)
            else { return false }
            try acknowledgeIdentities(current, forPeer: peer)
            safetyLog.notice("change accepted automatically, directory confirmed it: \(safetyNumberSummary(peer: peer))")
            identityAcknowledged(peer: peer)
            return true
        } catch {
            log.error("directory acknowledgement failed: \(error)")
            return false
        }
    }

    private func acknowledgeIdentities(_ identities: Set<Data>, forPeer peer: String) throws {
        let value = try JSONEncoder().encode(identities.sorted { $0.lexicographicallyPrecedes($1) })
        try storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
            [.text(Self.identityAcknowledgementKey(forPeer: peer)), .blob(value)]
        )
    }

    /// Also reads the legacy single-key format.
    private func acknowledgedIdentities(forPeer peer: String) throws -> Set<Data>? {
        try IdentityAcknowledgement.acknowledged(forPeer: peer, storage: storage)
    }

    func noteBlockedSafetyWarning(peer: String) {
        safetyLog.notice("showing safety number warning for \(DebugLog.shared.tag(peer: peer))")
        guard let conversationId = try? storage.messages.conversation(withPeer: peer, username: nil) else { return }
        blockedSafetyWarningConversationId = conversationId
        refreshConversations()
    }

    // MARK: - Reactions

    /// Sends a control message to the 1:1 peer or every other group member.
    /// Non-ephemeral content is mirrored to our own devices.
    private func sendToConversation(
        _ content: Relay_Content_Content, conversationId: String,
        timestamp: Int64, ephemeral: Bool = false
    ) async {
        var content = content
        let recipients: [String]
        let syncPeer: String
        if let group = group(for: conversationId) {
            content.groupID = group.id
            recipients = group.members.filter { $0 != credentials.accountId && !isBlocked($0) }
            syncPeer = group.id
        } else if let peer = resolvedPeerAccount(for: conversationId),
                  peer != noteToSelfAccount, peer != Self.relayLocalAccount,
                  !(ephemeral && isBlocked(peer)) {
            recipients = [peer]
            syncPeer = peer
        } else {
            return
        }
        guard let data = try? content.serializedData() else { return }
        for recipient in recipients {
            guard ephemeral else {
                await deliver(DeliveryQueue.Item(peer: recipient, kind: .control, content: data, clientTimestamp: timestamp))
                continue
            }
            do {
                try await sendContent(data, toPeer: recipient, clientTimestamp: timestamp, ephemeral: true)
            } catch {
                log.debug("control send skipped: \(error)")
            }
        }
        if !ephemeral {
            await sendSyncToOwnDevices(content: content, peer: syncPeer, timestamp: timestamp)
        }
    }

    func toggleReaction(_ emoji: String, on message: StoredMessage) {
        let conversationId = message.conversationId
        guard let peer = resolvedPeerAccount(for: conversationId) else { return }
        // In a group the conversation's peer is the group id, not the author.
        let targetAuthor = message.isOutgoing ? credentials.accountId : (message.senderAccount ?? peer)
        let remove = message.reactions.first(where: \.isOutgoing)?.emoji == emoji

        do {
            try storage.messages.setReaction(
                conversationId: conversationId,
                targetTimestamp: message.timestamp,
                author: credentials.accountId,
                isOutgoing: true,
                emoji: emoji,
                remove: remove
            )
            refreshActiveMessages(ifShowing: conversationId)
        } catch {
            log.error("store reaction failed: \(error)")
        }

        Task {
            var content = Relay_Content_Content()
            content.reaction.emoji = emoji
            content.reaction.targetAuthor = targetAuthor
            content.reaction.targetTimestamp = message.timestamp
            content.reaction.remove = remove
            content.reaction.timestamp = Int64(Date().timeIntervalSince1970 * 1000)
            await sendToConversation(content, conversationId: conversationId, timestamp: content.reaction.timestamp)
        }
    }

    // MARK: - Delete

    /// This device only; no tombstone is sent.
    func deleteMessage(_ messageId: String, in conversationId: String) {
        do {
            reapAttachmentBlobs(messageId: messageId)
            try storage.messages.deleteMessage(id: messageId)
            refreshConversations()
            refreshActiveMessages(ifShowing: conversationId)
        } catch {
            log.error("delete message failed: \(error)")
        }
    }

    /// Blob files live in the App Group container; the DB tracks only metadata.
    /// Removes ciphertext files whose messages are gone (expired, deleted
    /// chats). Rows are the source of truth; see `AttachmentBlobStore`.
    func sweepAttachmentFiles() {
        // A failed query must skip the sweep: an empty keep-list would delete
        // every cached file, including unsent ones.
        guard let rows = try? storage.database.query("SELECT id FROM attachments") else { return }
        attachmentStore.sweepOrphans(keeping: Set(rows.compactMap { $0.first?.string }))
    }

    private func reapAttachmentBlobs(messageId: String) {
        let ids = (try? storage.database.query(
            "SELECT id FROM attachments WHERE message_id = ?", [.text(messageId)]
        )) ?? []
        for row in ids {
            if let id = row.first?.string { attachmentStore.delete(id) }
        }
    }

    static let unsendWindow: TimeInterval = 24 * 60 * 60

    /// Own, non-deleted messages within the unsend window.
    func canUnsend(_ message: StoredMessage) -> Bool {
        guard message.isOutgoing, !message.isDeleted else { return false }
        let sentAt = Date(timeIntervalSince1970: Double(message.timestamp) / 1000)
        return Date().timeIntervalSince(sentAt) < Self.unsendWindow
    }

    /// Leaves a tombstone locally and on the peer. Queued like a normal message
    /// so it reaches an offline peer.
    func unsend(_ message: StoredMessage) {
        let conversationId = message.conversationId
        guard canUnsend(message) else { return }
        do {
            reapAttachmentBlobs(messageId: message.id)
            try storage.messages.markDeleted(id: message.id)
            refreshConversations()
            refreshActiveMessages(ifShowing: conversationId)
        } catch {
            log.error("local unsend failed: \(error)")
        }
        Task {
            var content = Relay_Content_Content()
            content.delete.targetTimestamp = message.timestamp
            content.delete.targetAuthor = credentials.accountId
            let ts = Int64(Date().timeIntervalSince1970 * 1000)
            await sendToConversation(content, conversationId: conversationId, timestamp: ts)
        }
    }

    func editMessage(_ message: StoredMessage, newBody: String) {
        let conversationId = message.conversationId
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            try storage.messages.editMessage(id: message.id, newBody: newBody)
            refreshConversations()
            refreshActiveMessages(ifShowing: conversationId)
        } catch {
            log.error("local message edit failed: \(error)")
            return
        }
        Task {
            var content = Relay_Content_Content()
            content.edit.targetTimestamp = message.timestamp
            content.edit.newBody = newBody
            content.edit.timestamp = now
            await sendToConversation(content, conversationId: conversationId, timestamp: now)
        }
    }

    // MARK: - Typing indicators

    /// Conversations we've told "started typing" and not yet "stopped".
    private var typingStartedSent: Set<String> = []

    func sendTyping(_ action: Relay_Content_TypingMessage.Action, in conversationId: String) {
        if isMessageRequest(conversationId) { return }
        // When typing indicators are off, still send .stopped for a .started
        // that went out before the setting changed.
        if !PrivacyPreferences.sendTypingEnabled {
            guard action == .stopped, typingStartedSent.remove(conversationId) != nil else { return }
        } else if action == .started {
            typingStartedSent.insert(conversationId)
        } else {
            typingStartedSent.remove(conversationId)
        }
        Task {
            var content = Relay_Content_Content()
            content.typing.action = action
            content.typing.timestamp = Int64(Date().timeIntervalSince1970 * 1000)
            await sendToConversation(
                content, conversationId: conversationId,
                timestamp: content.typing.timestamp, ephemeral: true
            )
        }
    }

    /// Lets a group chat name who is typing.
    private(set) var typingSenders: [String: String] = [:]

    // MARK: In-app banners

    /// A message for another chat while the app is open, shown as a banner
    /// at the top instead of the system notification.
    struct InAppBanner: Identifiable, Equatable {
        let id = UUID()
        let conversationId: String
        let title: String
        let body: String
        let avatarName: String
        let avatarData: Data?
    }
    var inAppBanner: InAppBanner?
    private var lastBannerAt: [String: Date] = [:]

    /// True when this chat's banner was just shown (the system notification
    /// for the same message should then stay quiet).
    func bannerRecentlyShown(for conversationId: String) -> Bool {
        lastBannerAt[conversationId].map { Date().timeIntervalSince($0) < 15 } ?? false
    }

    /// Shows a banner for a message in another chat, following the same rules
    /// as notifications: nothing for the open chat, muted chats, requests or
    /// chats hidden by Panic Mode; no text where previews are off.
    private func noteLiveMessage(_ id: String) {
        liveMessageIds.append(id)
        if liveMessageIds.count > 50 { liveMessageIds.removeFirst(liveMessageIds.count - 50) }
    }

    func isLiveMessage(_ id: String) -> Bool { liveMessageIds.contains(id) }

    func presentInAppBanner(conversationId: String, senderAccount: String?, text: String?, fallbackTitle: String? = nil) {
        guard UIApplication.shared.applicationState == .active,
              conversationId != activeConversationId,
              !PanicModeManager.shared.isHidden(conversationId),
              !isConversationMuted(conversationId),
              !FocusFilterState.shared.silences(conversationId),
              let conv = conversations.first(where: { $0.id == conversationId }), !conv.isRequest
        else { return }
        let preview = NotificationPreviewSetting.current
        let textAllowed = preview.showsContent && !conv.hidePreviews && !conv.requireBiometricChat
            && conv.disappearingSeconds == 0
        let sender = senderAccount.map { displayName(forAccount: $0) }
        let group = conv.isGroup ? group(for: conversationId) : nil
        let chatName = group?.name ?? sender ?? fallbackTitle.flatMap { $0.isEmpty ? nil : $0 }
            ?? displayName(forAccount: conv.peerAccount)
        var body = textAllowed ? (text ?? "") : "New message"
        if body.isEmpty { body = "New message" }
        if textAllowed, conv.isGroup, let sender { body = "\(sender): \(body)" }
        lastBannerAt[conversationId] = Date()
        inAppBanner = InAppBanner(
            conversationId: conversationId,
            title: preview.showsSenderName ? chatName : "Relay",
            body: body,
            avatarName: preview.showsSenderName ? chatName : "Relay",
            avatarData: preview.showsSenderName
                ? (group != nil ? group?.avatarData : senderAccount.flatMap { peerAvatarData(forAccount: $0) })
                : nil
        )
    }
    /// Everyone typing in each chat (groups can have several), newest last.
    private(set) var typingPeople: [String: [String]] = [:]
    private var typingPersonResets: [String: Task<Void, Never>] = [:]

    /// "Sam is typing…", "Sam and Alex are typing…", "3 people are typing…".
    func typingDescription(for conversationId: String) -> String? {
        let people = (typingPeople[conversationId] ?? []).map { displayName(forAccount: $0) }
        switch people.count {
        case 0: return nil
        case 1: return "\(people[0]) is typing\u{2026}"
        case 2: return "\(people[0]) and \(people[1]) are typing\u{2026}"
        default: return "\(people.count) people are typing\u{2026}"
        }
    }

    private func setPersonTyping(_ account: String, in conversationId: String, _ typing: Bool) {
        let key = conversationId + "|" + account
        typingPersonResets[key]?.cancel()
        typingPersonResets[key] = nil
        var people = typingPeople[conversationId] ?? []
        people.removeAll { $0 == account }
        if typing {
            people.append(account)
            typingPersonResets[key] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.setPersonTyping(account, in: conversationId, false)
            }
        }
        typingPeople[conversationId] = people.isEmpty ? nil : people
    }

    private func applyPeerTyping(started: Bool, peerAccount: String?, groupConversationId: String? = nil) {
        guard let peerAccount,
              let conversationId = groupConversationId ?? existingConversation(withPeer: peerAccount) else { return }
        setPersonTyping(peerAccount, in: conversationId, started)
        typingResetTasks[conversationId]?.cancel()
        typingResetTasks.removeValue(forKey: conversationId)
        if !started {
            // In a group, others may still be typing.
            if let still = typingPeople[conversationId]?.last {
                typingSenders[conversationId] = still
                return
            }
            typingConversations.remove(conversationId)
            typingSenders.removeValue(forKey: conversationId)
            return
        }
        typingConversations.insert(conversationId)
        typingSenders[conversationId] = peerAccount
        // Typing frames are never queued, so a "stopped" can be lost.
        typingResetTasks[conversationId] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.typingConversations.remove(conversationId)
            self?.typingSenders.removeValue(forKey: conversationId)
            self?.typingResetTasks.removeValue(forKey: conversationId)
        }
    }

    private func clearPeerTyping(for conversationId: String) {
        for account in typingPeople[conversationId] ?? [] {
            setPersonTyping(account, in: conversationId, false)
        }
        typingResetTasks[conversationId]?.cancel()
        typingResetTasks.removeValue(forKey: conversationId)
        typingConversations.remove(conversationId)
        typingSenders.removeValue(forKey: conversationId)
    }

    /// The 1:1 chat with `account`, if there is one.
    func directConversationId(withPeer account: String) -> String? {
        conversations.first { $0.peerAccount == account && $0.groupId == nil }?.id
    }

    private func existingConversation(withPeer account: String) -> String? {
        try? storage.database.query(
            "SELECT id FROM conversations WHERE peer_account = ?", [.text(account)]
        ).first?.first?.string
    }

    // MARK: - Peer device bookkeeping

    // MARK: Post-quantum envelope layer

    /// A peer device that has published an envelope key before has none now
    /// (or only one with a bad signature): never fall back to the bare sealed
    /// message, or the relay could strip keys to undo the layer.
    nonisolated struct EnvelopeKeyMissing: Error {}

    struct PeerEnvelopeKeys: Codable {
        struct Key: Codable { let keyId: UInt32; let publicKey: Data }
        var fetchedAt: Date
        var keys: [UInt32: Key]
        /// Devices that have had a valid key; they must always get the layer.
        var required: Set<UInt32>
    }

    /// Envelope keys are refetched after this long, so a peer's rotation
    /// reaches us well within the 30 days their replaced key stays usable.
    private static let envelopeKeysMaxAge: TimeInterval = 3 * 24 * 3600
    /// A device without a key (an older build) is looked up again after this.
    private static let envelopeKeysMissingRetry: TimeInterval = 3600
    /// When a fetch last failed, per account; fetches pause for ten minutes.
    private var envelopeKeyFetchFailedAt: [String: Date] = [:]

    /// Wraps a sealed-sender message for one peer device in the post-quantum
    /// envelope layer, when that device has published a key.
    private func addEnvelopeLayer(_ sealed: Data, account: String, deviceId: UInt32, accessKey: Data) async throws -> Data {
        var cache = peerEnvelopeKeys(account)
        let age = cache.map { Date().timeIntervalSince($0.fetchedAt) } ?? .infinity
        if age > Self.envelopeKeysMaxAge || (cache?.keys[deviceId] == nil && age > Self.envelopeKeysMissingRetry) {
            cache = await refreshPeerEnvelopeKeys(account, accessKey: accessKey) ?? cache
        }
        if let key = cache?.keys[deviceId] {
            return try PQEnvelope.seal(sealed, toPublicKey: key.publicKey, keyId: key.keyId)
        }
        if cache?.required.contains(deviceId) == true {
            // Look once more right away before giving up on this device.
            if age <= Self.envelopeKeysMissingRetry, let fresh = await refreshPeerEnvelopeKeys(account, accessKey: accessKey),
               let key = fresh.keys[deviceId] {
                return try PQEnvelope.seal(sealed, toPublicKey: key.publicKey, keyId: key.keyId)
            }
            log.warning("peer device lost its envelope key; not sending without the layer")
            throw EnvelopeKeyMissing()
        }
        return sealed
    }

    func peerEnvelopeKeys(_ account: String) -> PeerEnvelopeKeys? {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text("peer-envkeys:\(account)")]
        ).first?.first?.data) ?? nil else { return nil }
        return try? JSONDecoder().decode(PeerEnvelopeKeys.self, from: data)
    }

    /// Fetches and checks a peer's envelope keys; nil if the fetch failed.
    /// Only keys signed by the identity key we hold for the peer are kept.
    private func refreshPeerEnvelopeKeys(_ account: String, accessKey: Data) async -> PeerEnvelopeKeys? {
        if let failedAt = envelopeKeyFetchFailedAt[account], Date().timeIntervalSince(failedAt) < 600 { return nil }
        let fetched: [RelayAPIClient.EnvelopeKey]
        do {
            fetched = try await api.fetchEnvelopeKeys(account: account, accessKey: accessKey)
            envelopeKeyFetchFailedAt[account] = nil
        } catch {
            envelopeKeyFetchFailedAt[account] = Date()
            log.info("envelope key fetch failed: \(error)")
            return nil
        }
        var entry = PeerEnvelopeKeys(fetchedAt: Date(), keys: [:], required: peerEnvelopeKeys(account)?.required ?? [])
        for key in fetched {
            guard let address = try? ProtocolAddress(name: account, deviceId: key.deviceId),
                  key.publicKey.count == PQEnvelope.publicKeyLength,
                  engine.verifyPeerIdentitySignature(
                    key.signature, message: PQEnvelope.signedMessage(keyId: key.keyId, publicKey: key.publicKey),
                    from: address) else {
                log.warning("envelope key with a bad signature ignored")
                continue
            }
            entry.keys[key.deviceId] = .init(keyId: key.keyId, publicKey: key.publicKey)
            entry.required.insert(key.deviceId)
        }
        if let data = try? JSONEncoder().encode(entry) {
            try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                      [.text("peer-envkeys:\(account)"), .blob(data)])
        }
        return entry
    }

    /// Makes (or rotates) this device's envelope key and publishes it when the
    /// relay doesn't have it yet. Run each time the socket connects.
    private func publishEnvelopeKeyIfNeeded() async {
        do {
            let keys = EnvelopeKeys(storage: storage)
            let current = try keys.current()
            guard current.needsUpload else { return }
            let signature = try engine.signWithIdentity(
                PQEnvelope.signedMessage(keyId: current.keyId, publicKey: current.publicKey))
            try await api.uploadEnvelopeKey(keyId: current.keyId, publicKey: current.publicKey, signature: signature)
            try keys.markPublished(current.keyId)
        } catch {
            log.warning("envelope key publish failed: \(error)")
        }
    }

    struct PeerDevice: Codable {
        let id: UInt32
        let mailboxId: String?
        let registrationId: UInt32
    }

    func knownDevices(ofPeer account: String) -> [PeerDevice] {
        guard let data = try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text("peer-devices:\(account)")]
        ).first?.first?.data else { return [] }
        return (try? JSONDecoder().decode([PeerDevice].self, from: data)) ?? []
    }

    func storeKnownDevices(_ devices: [PeerDevice], ofPeer account: String) throws {
        try storage.database.run(
            "INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
            [.text("peer-devices:\(account)"), .blob(try JSONEncoder().encode(devices))]
        )
    }

    // MARK: - Share Extension bridge

    // Unencrypted list in App Group storage so the Share Extension can show a
    // picker without the database keys.
    private var lastShortcutChats = ""
    private var lastWidgetFingerprint = ""

    private func updateShareConversationList() {
        let panic = PanicModeManager.shared
        let summaries = conversations.filter {
            !$0.archived && !$0.isRequest && !panic.isMarkedHidden($0.id)
        }.map { conv -> ShareConversationSummary in
            let name: String
            if let gid = conv.groupId {
                name = displayName(forAccount: gid)
            } else {
                name = displayName(forAccount: conv.peerAccount)
            }
            return ShareConversationSummary(
                id: conv.id,
                displayName: name,
                initials: ShareBridge.makeInitials(name),
                isGroup: conv.groupId != nil,
                // Muted chats don't light up the widget, as on the app badge.
                unreadCount: isConversationMuted(conv.id) ? 0 : conv.unreadCount
            )
        }
        ShareBridge.writeConversations(summaries)
        // The widget redraws only when what it shows changed.
        let fingerprint = summaries.prefix(4).map { "\($0.id):\($0.displayName):\($0.unreadCount ?? 0)" }.joined(separator: "|")
            + "|\(summaries.reduce(0) { $0 + ($1.unreadCount ?? 0) })"
        if fingerprint != lastWidgetFingerprint {
            lastWidgetFingerprint = fingerprint
            WidgetCenter.shared.reloadAllTimelines()
        }
        let chatNames = summaries.map { "\($0.id):\($0.displayName)" }.joined(separator: "|")
        if chatNames != lastShortcutChats {
            lastShortcutChats = chatNames
            RelayShortcuts.updateAppShortcutParameters()
        }
        // The picture on this chat's notifications: their photo, or the
        // coloured letter the chat list shows, small enough for the extension.
        let names = Dictionary(summaries.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        for conv in conversations {
            guard let name = names[conv.id] else { continue }
            let photo = peerAvatarData(forAccount: conv.peerAccount)
            var hasher = Hasher()
            hasher.combine(name)
            hasher.combine(photo)
            let fingerprint = hasher.finalize()
            guard exportedAvatarFingerprints[conv.id] != fingerprint else { continue }
            guard let rendered = Self.notificationAvatar(name: name, photo: photo) else { continue }
            exportedAvatarFingerprints[conv.id] = fingerprint
            ShareBridge.writeAvatar(rendered, forConversationId: conv.id)
        }
    }

    /// What's been written for each chat's notification picture this run.
    @ObservationIgnored private var exportedAvatarFingerprints: [String: Int] = [:]

    static func notificationAvatar(name: String, photo: Data?) -> Data? {
        let renderer = ImageRenderer(content: AvatarView(name: name, size: 128, imageData: photo))
        renderer.scale = 2
        return renderer.uiImage?.pngData()
    }

    // Sends every PendingShare left by the Share Extension, Siri or a quick
    // reply, oldest first, and returns the last one's conversation id for
    // navigation.
    func processPendingShare() async -> String? {
        var lastConversationId: String?
        for share in ShareBridge.readAndClearPendingShares() {
            lastConversationId = await sendPendingShare(share)
        }
        return lastConversationId
    }

    private func sendPendingShare(_ share: PendingShare) async -> String {
        let conversationId = share.conversationId
        let caption = share.caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let text = share.text, !text.isEmpty {
            await sendMessage(caption.isEmpty ? text : caption + "\n" + text, in: conversationId)
        } else if let imageData = share.imageData {
            // Shared photos carry the original file's EXIF/GPS; re-encode.
            guard let clean = MediaSanitizer.photo(imageData, original: Supporter.shared.hasAccountPerks) else {
                postRelayNotice("Couldn't send the shared photo.")
                return conversationId
            }
            let attachment = PendingAttachment(
                data: clean.data, contentType: clean.contentType, filename: nil,
                width: clean.width, height: clean.height
            )
            await sendMessage(caption, in: conversationId, attachments: [attachment])
        } else if let fileData = share.fileData, let name = share.filename {
            let type = UTType(filenameExtension: (name as NSString).pathExtension)
            let ct = type?.preferredMIMEType ?? "application/octet-stream"
            var data = fileData
            if let type, type.conforms(to: .quickTimeMovie) || type.conforms(to: .mpeg4Movie) {
                // A shared video loses its location metadata like a picked one.
                // (Other formats, which AVFoundation can't rewrite, go as files.)
                guard let clean = await MediaSanitizer.video(fileData, contentType: ct) else {
                    postRelayNotice("Couldn't send the shared video.")
                    return conversationId
                }
                data = clean
            }
            let attachment = PendingAttachment(
                data: data, contentType: ct, filename: name, width: 0, height: 0
            )
            await sendMessage(caption, in: conversationId, attachments: [attachment])
        }
        return conversationId
    }

    // Feeds share-sheet and Siri suggestions.
    private func donateInteraction(peerAccount account: String, conversationId: String) {
        // Siri's store is outside the encrypted DB: only when the user opted
        // in, and never for panic-hidden chats.
        guard PrivacyPreferences.shareSuggestionsEnabled,
              !PanicModeManager.hiddenConversationIdsSnapshot().contains(conversationId) else { return }
        let name = displayName(forAccount: account)
        // Identify the person by conversation id, not account id: these
        // donations live in Siri's store, outside the app.
        let handle = INPersonHandle(value: conversationId, type: .unknown)
        let avatarImage = peerAvatarData(forAccount: account).flatMap { INImage(imageData: $0) }
        let person = INPerson(
            personHandle: handle,
            nameComponents: nil,
            displayName: name,
            image: avatarImage,
            contactIdentifier: contactLink(forAccount: account)?.contactId,
            customIdentifier: conversationId
        )
        let intent = INSendMessageIntent(
            recipients: [person],
            outgoingMessageType: .outgoingMessageText,
            content: nil,
            speakableGroupName: nil,
            conversationIdentifier: conversationId,
            serviceName: "Relay",
            sender: nil,
            attachments: nil
        )
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = conversationId
        interaction.donate { _ in }
    }

    // MARK: - View state refresh

    func peerAccount(for conversationId: String) throws -> String? {
        try storage.database.query(
            "SELECT peer_account FROM conversations WHERE id = ?", [.text(conversationId)]
        ).first?.first?.string
    }

    private var conversationsRefreshDirty = false

    func refreshConversations() {
        // The connection loop refreshes once at queueDrained.
        guard !isDrainingQueue else { return }
        // Coalesce bursts into one deferred update; the query runs off-main.
        guard !conversationsRefreshScheduled else {
            // The in-flight query may predate this change; run once more after.
            conversationsRefreshDirty = true
            return
        }
        conversationsRefreshScheduled = true
        conversationsRefreshDirty = false
        conversationsRefreshVersion &+= 1
        let version = conversationsRefreshVersion
        let messageStore = storage.messages
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try messageStore.conversations() }
            // Chats hidden by Panic Mode don't count toward the badge.
            let hidden = PanicModeManager.hiddenConversationIdsSnapshot()
            let unread = (try? result.get())?.reduce(0) { hidden.contains($1.id) ? $0 : $0 + $1.unreadCount } ?? 0
            // Gather Spotlight inputs on the main actor, index off-main so image
            // decoding doesn't hitch the UI.
            let indexItems: [SpotlightIndexer.IndexItem] = await MainActor.run { [weak self] in
                guard let self, self.conversationsRefreshVersion == version else { return [] }
                self.conversationsRefreshScheduled = false
                if self.conversationsRefreshDirty {
                    self.conversationsRefreshDirty = false
                    self.refreshConversations()
                }
                self.hasLoadedConversations = true
                // On failure keep conversations, so injected entries like Note to
                // Self stay visible.
                guard case .success(let convs) = result else { return [] }
                self.conversations = convs
                // A chat read here, from a notification action, on the watch
                // or on another device has nothing left to announce.
                self.removeDeliveredNotifications(forConversations: Set(convs.filter { $0.unreadCount == 0 }.map(\.id)))
                self.updateShareConversationList()
                self.scheduleAccountStorageUploadIfChanged()
                self.scheduleSiriPreviewWrite()
                return convs.map { conv in
                    let account = conv.groupId ?? conv.peerAccount
                    let name = conv.groupId.map { self.displayName(forAccount: $0) }
                        ?? self.displayName(forAccount: conv.peerAccount)
                    return SpotlightIndexer.IndexItem(
                        id: conv.id, name: name,
                        avatarData: self.peerAvatarData(forAccount: account)
                    )
                }
            }
            if !indexItems.isEmpty { SpotlightIndexer.index(indexItems) }
            try? await UNUserNotificationCenter.current().setBadgeCount(unread)
            ShareBridge.writeUnreadCount(unread)
        }
    }

    /// Loads the next page of older messages into the open chat.
    func loadEarlierMessages() {
        guard let conversationId = activeConversationId, hasEarlierMessages else { return }
        activeMessageLimit += Self.messagePageSize
        refreshActiveMessages(ifShowing: conversationId)
    }

    func refreshActiveMessages(ifShowing conversationId: String) {
        guard activeConversationId == conversationId else { return }
        let messageStore = storage.messages
        let limit = activeMessageLimit
        Task.detached(priority: .userInitiated) { [weak self] in
            // One extra row tells whether anything older exists.
            var msgs = (try? messageStore.messages(in: conversationId, limit: limit + 1)) ?? []
            let hasEarlier = msgs.count > limit
            if hasEarlier { msgs.removeFirst() }
            await MainActor.run { [weak self] in
                guard let self, self.activeConversationId == conversationId, self.activeMessageLimit == limit else { return }
                self.activeMessages = msgs
                self.hasEarlierMessages = hasEarlier
                self.activeMessagesRevision &+= 1
                self.messagesLoadedConversationId = conversationId
                if limit == Self.messagePageSize {
                    self.rememberMessagePage(conversationId, msgs, hasEarlier: hasEarlier)
                }
            }
        }
    }
}

/// Never-reused prekey ids, persisted in the encrypted kv table.
nonisolated final class KVPreKeyIdAllocator: PreKeyIdAllocating, @unchecked Sendable {
    private let database: Database

    init(database: Database) {
        self.database = database
    }

    func allocateIds(count: Int) throws -> Range<UInt32> {
        try database.transaction {
            let current = try database.query(
                "SELECT value FROM kv WHERE key = 'next-prekey-id'"
            ).first?.first?.data.flatMap { UInt32(String(bytes: $0, encoding: .utf8) ?? "") } ?? 1
            let next = current + UInt32(count)
            try database.run(
                "INSERT OR REPLACE INTO kv (key, value) VALUES ('next-prekey-id', ?)",
                [.blob(Data("\(next)".utf8))]
            )
            return current..<next
        }
    }
}
