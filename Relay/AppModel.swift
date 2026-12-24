//
//  AppModel.swift
//  Relay
//
//  Composition root: owns the Keychain/Secure Enclave store, boots the
//  encrypted database, and moves the app between onboarding and messaging.
//

import AppLock
import CryptoCore
import CryptoKit
import Foundation
import UserNotifications
import CoreSpotlight
import Intents
import Observation
import RelayCore
import RelayKit
import UIKit
import SecureStorage
import Security
import UIKit

// Keychain APIs are thread-safe; this lets us capture the store in @Sendable closures.
extension KeychainSecureStore: @retroactive @unchecked Sendable {}

@Observable
final class AppModel {
    enum Phase {
        case loading
        case onboarding
        case ready(MessagingService)
        /// The Relay PIN lock forgot the database key; only the PIN brings it back.
        case pinLocked
        case failed(String)
    }

    static let appGroupId = RelayStore.appGroupId
    private static let accountSecretName = "relay-account"
    private static let accessKeySecretName = MessagingService.accessKeySecretName
    /// Set once this device received the account's shared identity via linking.
    /// Secondaries linked without it hold a self-generated identity and see the
    /// re-link nudge.
    static let identityProvisionedKey = "relay.identityProvisioned"

    private(set) var phase: Phase = .loading {
        didSet {
            if case .ready(let service) = phase {
                Supporter.shared.attach(service)
            } else {
                // A later sign-in (maybe another account) publishes afresh.
                uploadedPushToken = nil
                publishedDeviceAuthKey = false
                publishedAccessKey = false
            }
        }
    }
    /// Show the one-time "create a passkey" prompt after a non-passkey sign-in.
    var shouldOfferPasskey = false
    /// The relay says this device was removed from the account (signed in
    /// elsewhere, or unlinked). The service has stopped; the data stays until
    /// the user chooses to delete it, because that frame isn't signed by the
    /// account and only an identity-signed remote wipe may erase data.
    var removedFromAccount = false
    /// Set when the relay says the account is suspended or this iPhone is
    /// banned; ContentView covers the app with AccountRestrictedView.
    var accountRestriction: AccountRestriction? {
        didSet { if accountRestriction == nil { restrictionRule = nil } }
    }
    /// The rule the relay says was broken (a report reason), remembered on
    /// this device so a banned iPhone still shows it after its account is gone.
    var restrictionRule: String? = RestrictionRule.load() {
        didSet { RestrictionRule.save(restrictionRule) }
    }

    /// A new device about to join an account asks the user to confirm it.
    struct LinkConfirmation: Identifiable {
        let id = UUID()
        let username: String
        let respond: (Bool) -> Void
    }
    var linkConfirmation: LinkConfirmation?
    /// A recovery key made at sign-up, shown once so it can be saved.
    var newRecoveryKey: String?
    /// A new account's recovery key is being made; the setup pages show it
    /// on their first page once it's ready.
    var recoveryKeyPending = false
    @ObservationIgnored private let passkeys = PasskeyAuthenticator()
    /// relay://add/<username>
    var pendingDeepLinkUsername: String?
    /// relay://join/<token> invite link.
    var pendingGroupInviteToken: String?
    /// A call link opened from outside (universal link or relay://call/…).
    var pendingCallLink: (callId: String, host: String, secret: String)?
    /// One-time relay://contact/<token> link.
    var pendingContactInviteToken: String?
    /// Set when the user taps a message notification.
    var pendingNotificationConversationId: String?
    /// Reply Privately: the group message to quote once its sender's chat opens.
    struct PrivateReply { let conversationId: String; let message: StoredMessage }
    var pendingPrivateReply: PrivateReply?
    /// relay://scan (the Scan QR Code control): open the scanner.
    var pendingScanQR = false
    /// relay://compose (New Message control or shortcut): open the new-chat sheet.
    var pendingCompose = false
    /// Bumped when `deferredInvite` (stored in UserDefaults) changes.
    var deferredInviteVersion = 0
    /// relay://import-whatsapp, from the share extension: open the importer.
    var pendingWhatsAppImport = false
    /// What's New after an update; the notification explanation after sign-in.
    var showWhatsNew = false
    var showNotificationPrimer = false
    /// The optional phone-number step, once, right after a new account.
    var showPhoneOnboarding = false
    /// The setup pages after a new account (SetupFlowView). Debug builds
    /// launched with `-relayShowSetup YES` show them to try.
    #if DEBUG
    var showSetup = UserDefaults.standard.bool(forKey: "relayShowSetup")
    #else
    var showSetup = false
    #endif
    /// A proxy link that was opened, waiting for the user to confirm it.
    var pendingProxy: RelayProxy.Address?
    /// The latest check of the proxy in use; nil when there's no proxy.
    var proxyStatus: ProxyStatus?
    /// The backup address in use because the main one is blocked, if any
    /// (RelayFallback). Treated like a proxy.
    var fallbackHost: String? = RelayFallback.hostInUse(primary: RelayConfig.serverURL)
    @ObservationIgnored private lazy var fallbackObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: RelayFallback.didChange, object: nil, queue: .main
    ) { [weak self] _ in
        Task { @MainActor in self?.refreshFallbackHost() }
    }

    func refreshFallbackHost() {
        _ = fallbackObserver
        let host = RelayFallback.hostInUse(primary: RelayConfig.serverURL)
        if host != fallbackHost { fallbackHost = host }
    }
    @ObservationIgnored private var proxyMonitorTask: Task<Void, Never>?

    /// Reconnects through the current proxy setting: the running service is
    /// rebuilt so every connection picks up the new route.
    func applyProxyChange() async {
        startProxyMonitor()
        guard case .ready(let service) = phase else { return }
        service.stop()
        phase = .loading
        await boot()
    }

    /// Re-checks the proxy now and every 10 minutes while Relay is open, so a
    /// proxy that starts blocking, slowing or tampering is flagged.
    func startProxyMonitor() {
        proxyMonitorTask?.cancel()
        guard let address = RelayProxy.active else {
            proxyStatus = nil
            return
        }
        proxyMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                let status = await RelayProxy.check(address, relay: RelayConfig.serverURL)
                guard !Task.isCancelled, RelayProxy.active == address else { return }
                self?.proxyStatus = status
                try? await Task.sleep(for: .seconds(600))
            }
        }
    }

    var isReady: Bool {
        if case .ready = phase { return true }
        return false
    }
    private let keychain = KeychainSecureStore(
        configuration: KeychainConfiguration(accessGroup: appGroupId)
    )
    /// Everything that locks Relay: the PIN lock, the distress PIN, the Face ID
    /// screen lock and the Panic Mode control. This model is its database.
    let appLock: AppLock
    @ObservationIgnored private var lockShield: AppLockShield?
    @ObservationIgnored private var panicControl: PanicControlObserver?

    init() {
        appLock = AppLock(
            keychain: KeychainSecureStore(configuration: KeychainConfiguration(accessGroup: Self.appGroupId)),
            authenticator: BiometricAuthenticator(),
            panicControlRequestedAt: { PanicModeManager.controlLockRequestedAt }
        )
        let shield = AppLockShield(model: self)
        lockShield = shield
        appLock.database = self
        appLock.presenter = shield
        appLock.hiddenChats = PanicModeManager.shared
        panicControl = PanicControlObserver(appLock: appLock)
    }
    /// Certificate-pinned session shared by every relay connection.
    /// Follows the proxy setting (RelayTLS rebuilds it when that changes).
    private var session: URLSession { RelayTLS.sharedSession }
    /// Latest APNs device token (hex), uploaded once a session exists.
    private var apnsTokenHex: String?
    /// Background task assertion that keeps the WebSocket alive after backgrounding.
    private var keepAliveBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Fires after 25s in the background to close the socket and let APNs take over.
    private var backgroundDisconnectTask: Task<Void, Never>?

    private struct SavedAccount: Codable {
        let accountId: String
        let deviceId: UInt32
        let password: String
        let serverURL: URL
        let username: String?
        let email: String?
        let supabaseUserId: String?  // optional: older saves didn't record it
    }

    func boot() async {
        DebugLogSetting.configure()
        refreshFallbackHost()  // also starts listening for switches
        Self.removeRetiredICloudBackup()
        if proxyMonitorTask == nil { startProxyMonitor() }
        do {
            guard let data = try keychain.loadSecret(for: Self.accountSecretName) else {
                phase = .onboarding
                return
            }
            let saved = try JSONDecoder().decode(SavedAccount.self, from: data)
            // The Relay PIN comes first: the key was forgotten (Forget mode),
            // or Ask mode's every launch.
            guard appLock.mayOpenDatabase() else {
                phase = .pinLocked
                return
            }
            let service = try await makeService(
                credentials: RelayCredentials(
                    accountId: saved.accountId,
                    deviceId: saved.deviceId,
                    password: saved.password
                ),
                serverURL: saved.serverURL,
                username: saved.username
            )
            await keepRegisteredDeviceAuthKey(service)
            service.start()
            phase = .ready(service)
            uploadPushTokenIfReady()
            publishDeviceAuthorizationKeyIfReady()
            publishAccessKeyIfReady()
        } catch {
            RelayLog("account")
                .error("boot failed: \(error)")
            phase = .failed("Relay couldn't open the encrypted storage on this device. This can happen right after a restart, before the device has been unlocked — unlock it and try again.")
        }
    }

    /// Earlier builds could create the device auth key twice at once (see
    /// KeychainSecureStore's creation lock), leaving two keys of which the
    /// relay knows one. Finds the one the relay accepts and deletes the rest,
    /// before anything else signs with the wrong one.
    private func keepRegisteredDeviceAuthKey(_ service: MessagingService) async {
        let keychain = self.keychain
        guard let candidates = try? keychain.deviceAuthorizationPublicKeyCandidates(), candidates.count > 1 else { return }
        let log = RelayLog("account")
        for publicKey in candidates {
            let probe = RelayAPIClient(
                baseURL: service.serverURL, credentials: service.credentials,
                signer: RelayClosureSigner(
                    sign: { try? keychain.signDeviceAuthorizationPayload($0, usingPublicKey: publicKey) },
                    publicKey: { publicKey }
                )
            )
            if (try? await probe.listDevices()) != nil {
                try? keychain.keepOnlyDeviceAuthorizationKey(publicKey: publicKey)
                log.notice("removed \(candidates.count - 1) unregistered device auth key(s)")
                return
            }
        }
        log.error("none of \(candidates.count) device auth keys is registered")
    }

    /// Retries `boot()` from the "Storage Unavailable" screen.
    /// iCloud Backup was replaced by the message history backup on the relay.
    /// Its key and settings are cleared from this device once; backups already
    /// in the user's iCloud are left for them to delete.
    private static func removeRetiredICloudBackup() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "relay.icloudBackup.enabled") != nil
            || defaults.object(forKey: "relay.icloudBackup.lastAt") != nil else { return }
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "relay.icloudBackup.recoveryKey",
        ] as CFDictionary)
        for key in ["relay.icloudBackup.enabled", "relay.icloudBackup.lastAt", "relay.icloudBackup.lastDigest",
                    "relay.backup.failureNoticed"] {
            defaults.removeObject(forKey: key)
        }
    }

    func retryBoot() async {
        phase = .loading
        await boot()
    }

    /// Returns true if the keychain already holds relay credentials for this sign-in's user ID.
    /// Used by onboarding to decide whether to show the setup screen after OAuth.
    func hasExistingRelayAccount(forUserId userId: String) -> Bool {
        guard !userId.isEmpty,
              let data = try? keychain.loadSecret(for: Self.accountSecretName),
              let saved = try? JSONDecoder().decode(SavedAccount.self, from: data)
        else { return false }
        return saved.supabaseUserId == userId
    }

    /// Keeps the WebSocket alive for ~25s after backgrounding so quick app
    /// switches reconnect instantly. After that the socket closes, the relay
    /// marks the device offline, and APNs takes over.
    /// Relay left the screen. App Lock goes first: it may close the database,
    /// and what's below only keeps a running service alive.
    func didEnterBackground(inCall: Bool) {
        appLock.didEnterBackground(inCall: inCall)
        if !inCall { enterBackground() }
    }

    private func enterBackground() {
        backgroundDisconnectTask?.cancel()
        // Receipts and sync copies waiting out their random delay go now,
        // while there's still time to send them.
        if case .ready(let service) = phase { service.flushDeferredSends() }

        // iOS is reclaiming background time; stop now. The expiry handler runs on
        // the main thread, same as this actor.
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "relay-keep-alive") { [weak self] in
            guard let self else { return }
            let id = self.keepAliveBackgroundTask
            self.keepAliveBackgroundTask = .invalid
            // The expiry handler must end the task before it returns, or iOS
            // kills the app; stop() also stops further envelopes from starting.
            if case .ready(let service) = self.phase { service.stop() }
            UIApplication.shared.endBackgroundTask(id)
        }
        keepAliveBackgroundTask = bgTask

        backgroundDisconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled else { return }
            let service: MessagingService? = await MainActor.run { [weak self] in
                guard let self, case .ready(let service) = self.phase else { return nil }
                service.stop()
                return service
            }
            await service?.waitForInFlightProcessing()
            await MainActor.run { [weak self] in
                guard let self else { return }
                let id = self.keepAliveBackgroundTask
                self.keepAliveBackgroundTask = .invalid
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
            }
        }
    }

    func enterForeground() {
        startProxyMonitor()
        refreshFallbackHost()
        // The socket may still be alive.
        backgroundDisconnectTask?.cancel()
        backgroundDisconnectTask = nil
        if keepAliveBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(keepAliveBackgroundTask)
            keepAliveBackgroundTask = .invalid
        }

        if case .ready(let service) = phase {
            service.start()  // no-op if the socket is already running
            service.markActiveConversationReadOnForeground()
            Task { await Supporter.shared.sync() }
            Task { await service.ensureNoteToSelf() }
            // A WhatsApp export the share extension left: open the importer.
            if WhatsAppImportView.stagedExport() != nil { pendingWhatsAppImport = true }
            Task {
                if let convId = await service.processPendingShare() {
                    pendingNotificationConversationId = convId
                }
            }
        }
    }

    /// Drains Siri-queued shares from BGAppRefreshTask when the foreground socket
    /// has already closed: reconnects briefly, sends, then closes again.
    func handleBackgroundRefresh() async {
        guard case .ready(let service) = phase else { return }
        let wasDisconnected = service.connectionState == .disconnected
        if wasDisconnected { service.start() }

        for _ in 0..<20 {
            if service.connectionState == .connected { break }
            try? await Task.sleep(for: .milliseconds(500))
        }

        if service.connectionState == .connected {
            _ = await service.processPendingShare()
            await service.flushDueScheduledMessages()
            await service.resendWaitingSends()
        }

        if wasDisconnected { service.stop() }
    }

    /// Points the existing account at a new relay URL and reconnects without
    /// wiping local data. Returns an error message on failure, nil on success.
    @discardableResult
    func updateServerURL(_ url: URL) async -> String? {
        guard case .ready(let old) = phase,
              let data = try? keychain.loadSecret(for: Self.accountSecretName),
              let saved = try? JSONDecoder().decode(SavedAccount.self, from: data)
        else { return "Not signed in." }
        old.stop()
        let updated = SavedAccount(
            accountId: saved.accountId, deviceId: saved.deviceId,
            password: saved.password, serverURL: url,
            username: saved.username, email: saved.email,
            supabaseUserId: saved.supabaseUserId
        )
        do {
            try keychain.storeSecret(JSONEncoder().encode(updated), for: Self.accountSecretName)
            let service = try await makeService(
                credentials: RelayCredentials(accountId: saved.accountId, deviceId: saved.deviceId, password: saved.password),
                serverURL: url, username: saved.username
            )
            service.start()
            phase = .ready(service)
            uploadPushTokenIfReady()
            publishDeviceAuthorizationKeyIfReady()
            publishAccessKeyIfReady()
            return nil
        } catch {
            return "Couldn't switch server: \(FriendlyError.message(for: error))"
        }
    }

    /// The token can arrive before or after onboarding, so it's stashed until a
    /// session exists.
    func setAPNSDeviceToken(_ data: Data) {
        apnsTokenHex = data.map { String(format: "%02x", $0) }.joined()
        uploadPushTokenIfReady()
    }

    /// What reached the relay for the running service; anything still false
    /// is sent again when the connection comes back (a launch while offline
    /// would otherwise leave push or private delivery off until next launch).
    private var uploadedPushToken: String?
    private var publishedDeviceAuthKey = false
    private var publishedAccessKey = false

    private func uploadPushTokenIfReady() {
        guard case .ready(let service) = phase, let token = apnsTokenHex else { return }
        service.onConnected = { [weak self] in self?.republishIfNeeded() }
        guard uploadedPushToken != token else { return }
        Task {
            if await service.uploadPushToken(token) { uploadedPushToken = token }
        }
    }

    private func republishIfNeeded() {
        if uploadedPushToken != apnsTokenHex { uploadPushTokenIfReady() }
        if !publishedDeviceAuthKey { publishDeviceAuthorizationKeyIfReady() }
        if !publishedAccessKey { publishAccessKeyIfReady() }
    }

    private func publishDeviceAuthorizationKeyIfReady() {
        guard case .ready(let service) = phase else { return }
        service.onConnected = { [weak self] in self?.republishIfNeeded() }
        let keychain = self.keychain
        Task {
            do {
                let publicKey = try keychain.deviceAuthorizationPublicKey()
                try await service.apiClient.setDeviceAuthorizationKey(publicKey)
                publishedDeviceAuthKey = true
            } catch {
                // Best effort; not yet required for device-list changes.
            }
        }
    }

    /// Ensures this account has a sealed-sender access key (32 random bytes,
    /// generated once, kept in the Keychain) and uploads it. Idempotent. Senders
    /// get the key with the prekey bundle and present it on the unauthenticated
    /// delivery path.
    private func publishAccessKeyIfReady() {
        guard case .ready(let service) = phase else { return }
        let keychain = self.keychain
        Task {
            let key: Data
            if let existing = try? keychain.loadSecret(for: Self.accessKeySecretName), existing.count == 32 {
                key = existing
            } else {
                var bytes = [UInt8](repeating: 0, count: 32)
                let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
                precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
                key = Data(bytes)
                try? keychain.storeSecret(key, for: Self.accessKeySecretName)
            }
            // Without this key no one can send to us privately (sealed sends
            // fail closed), so don't let a transient failure go unnoticed.
            for attempt in 1...3 {
                do {
                    try await service.apiClient.setAccessKey(key)
                    publishedAccessKey = true
                    return
                } catch {
                    RelayLog("account")
                        .error("access key upload failed (attempt \(attempt)): \(error)")
                    try? await Task.sleep(for: .seconds(2 * attempt))
                }
            }
        }
    }

    /// The account has a registration lock; onboarding prompts for the account
    /// password and retries.
    struct AccountPasswordRequiredError: LocalizedError {
        let incorrect: Bool
        var errorDescription: String? {
            incorrect ? "That account password is incorrect." : "Enter your account password to sign in on this device."
        }
    }

    struct NeedsUsernameError: LocalizedError {
        var errorDescription: String? { "Choose a username to finish setting up your account." }
    }

    /// Signs a Supabase-authenticated user into their relay account, creating it
    /// on first use. The relay verifies the Supabase access token itself, so this
    /// works for passwordless social-login accounts on any device. When `username`
    /// is nil and no account exists yet, throws `NeedsUsernameError`.
    func registerWithSignIn(serverURL: URL, accessToken: String, email: String, supabaseUserId: String, username: String?, displayName: String, accountPassword: String? = nil) async throws {
        // This device already holds credentials for this Supabase user. Resume
        // without hitting the server, which would provision a new device each time.
        if let data = try? keychain.loadSecret(for: Self.accountSecretName),
           let saved = try? JSONDecoder().decode(SavedAccount.self, from: data),
           (!supabaseUserId.isEmpty && saved.supabaseUserId == supabaseUserId)
             || (!email.isEmpty && saved.email == email)
             || saved.username == email {
            if case .ready = phase { return }
            do {
                // Persist a changed server URL so cold boots use it.
                if saved.serverURL != serverURL {
                    let updated = SavedAccount(
                        accountId: saved.accountId, deviceId: saved.deviceId,
                        password: saved.password, serverURL: serverURL,
                        username: saved.username, email: saved.email,
                        supabaseUserId: saved.supabaseUserId
                    )
                    try? keychain.storeSecret(JSONEncoder().encode(updated), for: Self.accountSecretName)
                }
                let service = try await makeService(
                    credentials: RelayCredentials(accountId: saved.accountId, deviceId: saved.deviceId, password: saved.password),
                    serverURL: serverURL, username: saved.username
                )
                service.start()
                phase = .ready(service)
                uploadPushTokenIfReady()
                publishDeviceAuthorizationKeyIfReady()
                publishAccessKeyIfReady()
            } catch {
                throw SetupError(step: "Restore saved session", underlying: error)
            }
            return
        }

        let password = Self.generateRandomPassword()
        let api = RelayAPIClient(baseURL: serverURL, credentials: nil, session: session)
        let outcome: OAuthProvisionOutcome
        do {
            if let accountPassword, !accountPassword.isEmpty {
                // Only a development relay asks inline; production asks
                // through a two-step challenge, which carries the salt.
                let proof = try await AccountPasswordKey.proof(for: accountPassword)
                outcome = try await api.provisionOAuth(
                    accessToken: accessToken, username: username,
                    devicePassword: password, accountPassword: proof
                )
            } else {
                outcome = try await api.provisionOAuth(
                    accessToken: accessToken, username: username, devicePassword: password
                )
            }
        } catch {
            throw SetupError(step: "Create relay account (\(serverURL.host ?? serverURL.absoluteString))", underlying: error)
        }

        switch outcome {
        case .usernameRequired:
            throw NeedsUsernameError()
        case .accountPasswordRequired(let incorrect):
            throw AccountPasswordRequiredError(incorrect: incorrect)
        case .twoStepRequired(let challenge):
            throw TwoStepNeededError(challenge: challenge, email: email, supabaseUserId: supabaseUserId)
        case .signedIn(let credentials, let resolvedUsername, let created):
            let service: MessagingService
            do {
                service = try await makeService(credentials: credentials, serverURL: serverURL, username: resolvedUsername)
            } catch {
                throw SetupError(step: "Open local storage", underlying: error)
            }
            if !displayName.isEmpty { service.setMyDisplayName(displayName) }

            let saved = SavedAccount(
                accountId: credentials.accountId,
                deviceId: credentials.deviceId,
                password: password,
                serverURL: serverURL,
                username: resolvedUsername,
                email: email,
                supabaseUserId: supabaseUserId
            )
            try keychain.storeSecret(JSONEncoder().encode(saved), for: Self.accountSecretName)
            service.start()
            phase = .ready(service)
            if let accountPassword, !accountPassword.isEmpty {
                UserDefaults.standard.set(true, forKey: MessagingService.hasAccountPasswordKey)
                // Keep the chat list with the account; on an existing account this also
                // restores it.
                Task {
                    await service.setAccountStorageKey(password: accountPassword)
                    if !created { await service.restoreAccountStorage() }
                }
            }
            if created {
                service.noteAccountCreated(username: resolvedUsername)
                showSetup = true
                showPhoneOnboarding = true
                offerRecoveryKey(service)
            } else {
                service.noteSignedIn(username: resolvedUsername)
            }
            offerPasskeyIfNeeded(service)
            uploadPushTokenIfReady()
            publishDeviceAuthorizationKeyIfReady()
            publishAccessKeyIfReady()
            // Prekey publication runs in the background; PreKeyMaintainer retries on
            // connect.
            Task {
                try? await service.publishInitialKeys()
            }
        }
    }

    // MARK: Passkeys

    static let passkeyPromptDismissedKey = "relay.passkeyPromptDismissed"

    /// Signs in with a passkey. With `autoFill`, waits for the user to pick one
    /// from the keyboard suggestions on a sign-in field; cancel with
    /// `cancelPasskeyAutoFill()`. A passkey satisfies registration lock, and its
    /// PRF output unlocks the chat list kept with the account.
    func signInWithPasskey(autoFill: Bool) async throws {
        let serverURL = RelayConfig.serverURL
        let api = RelayAPIClient(baseURL: serverURL, credentials: nil, session: session)
        let options = try await api.passkeyLoginOptions()
        let assertion = try await passkeys.assert(challenge: options.challenge, autoFill: autoFill)
        let password = Self.generateRandomPassword()
        let signedIn: (credentials: RelayCredentials, username: String)
        do {
            signedIn = try await api.signInWithPasskey(
                sessionId: options.sessionId, credentialId: assertion.credentialId,
                clientDataJSON: assertion.clientDataJSON, authenticatorData: assertion.authenticatorData,
                signature: assertion.signature, userHandle: assertion.userHandle, devicePassword: password
            )
        } catch RelayAPIError.http(401, _) {
            throw PasskeyError.failed("That passkey isn't linked to a Relay account any more.")
        } catch RelayAPIError.http(409, _) {
            throw PasskeyError.failed("This account has reached its device limit. Unlink a device first.")
        }
        let service = try await makeService(credentials: signedIn.credentials, serverURL: serverURL, username: signedIn.username)
        let saved = SavedAccount(
            accountId: signedIn.credentials.accountId, deviceId: signedIn.credentials.deviceId,
            password: password, serverURL: serverURL, username: signedIn.username,
            email: nil, supabaseUserId: nil
        )
        try keychain.storeSecret(JSONEncoder().encode(saved), for: Self.accountSecretName)
        service.start()
        phase = .ready(service)
        service.noteSignedIn(username: signedIn.username)
        if let prf = assertion.prfOutput {
            Task { await service.restoreAccountStorage(passkeyCredentialId: assertion.credentialId, prfOutput: prf) }
        }
        uploadPushTokenIfReady()
        publishDeviceAuthorizationKeyIfReady()
        publishAccessKeyIfReady()
        Task { try? await service.publishInitialKeys() }
    }

    func cancelPasskeyAutoFill() { passkeys.cancel() }

    /// Shown to the user with the name; logged (via `description`) without it.
    struct UsernameTakenError: LocalizedError, CustomStringConvertible {
        let name: String
        var hint = ""
        var errorDescription: String? { "@\(name) is already taken.\(hint)" }
        var description: String { "UsernameTakenError" }
    }

    /// Creates an account with no email: a username and a passkey. A recovery
    /// key is made straight away and shown once, since there's no email to
    /// recover with.
    func signUpWithPasskey(username: String, displayName: String) async throws {
        let serverURL = RelayConfig.serverURL
        let api = RelayAPIClient(baseURL: serverURL, credentials: nil, session: session)
        guard let options = try await api.passkeySignupOptions(username: username) else {
            throw UsernameTakenError(name: username)
        }
        let created = try await passkeys.register(
            challenge: options.challenge, userId: options.userId,
            userName: options.userName, excluding: []
        )
        let password = Self.generateRandomPassword()
        let signedUp = try await api.signUpWithPasskey(
            sessionId: options.sessionId, credentialId: created.credentialId,
            clientDataJSON: created.clientDataJSON, attestationObject: created.attestationObject,
            name: UIDevice.current.model, devicePassword: password
        )
        let service = try await makeService(credentials: signedUp.credentials, serverURL: serverURL, username: signedUp.username)
        if !displayName.isEmpty { service.setMyDisplayName(displayName) }
        let saved = SavedAccount(
            accountId: signedUp.credentials.accountId, deviceId: signedUp.credentials.deviceId,
            password: password, serverURL: serverURL, username: signedUp.username,
            email: nil, supabaseUserId: nil
        )
        try keychain.storeSecret(JSONEncoder().encode(saved), for: Self.accountSecretName)
        UserDefaults.standard.set(true, forKey: Self.passkeyPromptDismissedKey)
        service.start()
        phase = .ready(service)
        service.noteAccountCreated(username: signedUp.username)
        // The username-only sign-up skips the phone page: no number is the point.
        showSetup = true
        recoveryKeyPending = true
        uploadPushTokenIfReady()
        publishDeviceAuthorizationKeyIfReady()
        publishAccessKeyIfReady()
        Task { try? await service.publishInitialKeys() }
        Task {
            if let prf = created.prfOutput {
                await service.addPasskeySlot(credentialId: created.credentialId, prfOutput: prf)
            }
            await showNewRecoveryKey(service)
        }
    }

    /// Signs in with a recovery key. Skips the account password and email
    /// codes, replaces the account's other devices, and unlocks the chat list.
    func signInWithRecoveryKey(_ key: String) async throws {
        let serverURL = RelayConfig.serverURL
        let api = RelayAPIClient(baseURL: serverURL, credentials: nil, session: session)
        let password = Self.generateRandomPassword()
        let signedIn: (credentials: RelayCredentials, username: String)
        do {
            signedIn = try await api.signInWithRecoveryKey(authKey: RecoveryKey.authKey(key), devicePassword: password)
        } catch RelayAPIError.http(401, _) {
            throw PasskeyError.failed("That recovery key isn't right. Check it and try again.")
        } catch RelayAPIError.http(409, _) {
            throw PasskeyError.failed("This account has reached its device limit. Unlink a device first.")
        }
        let service = try await makeService(credentials: signedIn.credentials, serverURL: serverURL, username: signedIn.username)
        let saved = SavedAccount(
            accountId: signedIn.credentials.accountId, deviceId: signedIn.credentials.deviceId,
            password: password, serverURL: serverURL, username: signedIn.username,
            email: nil, supabaseUserId: nil
        )
        try keychain.storeSecret(JSONEncoder().encode(saved), for: Self.accountSecretName)
        service.start()
        phase = .ready(service)
        service.noteSignedIn(username: signedIn.username)
        Task { await service.restoreAccountStorage(recoveryKey: key) }
        uploadPushTokenIfReady()
        publishDeviceAuthorizationKeyIfReady()
        publishAccessKeyIfReady()
        Task { try? await service.publishInitialKeys() }
    }

    // MARK: Two-step verification

    /// A code sign-in needs its second step; onboarding asks for it and calls
    /// `completeTwoStep`.
    struct TwoStepNeededError: LocalizedError {
        let challenge: TwoStepRequired
        var email: String?
        var supabaseUserId: String?
        /// The number, for a phone sign-in.
        var phone: String?
        var errorDescription: String? { "Finish signing in with your second step." }
    }

    enum TwoStepInput { case code(String), pin(String), passkey }

    struct TwoStepFailedError: LocalizedError {
        /// The ticket ran out; the sign-in has to start again.
        let expired: Bool
        var errorDescription: String? {
            expired ? "This sign-in has expired. Start again." : "That isn't right. Check it and try again."
        }
    }

    /// Answers the second step. Signing in replaces the account's devices; a
    /// PIN or passkey also unlocks the backup.
    func completeTwoStep(_ needed: TwoStepNeededError, with input: TwoStepInput) async throws {
        let api = RelayAPIClient(baseURL: RelayConfig.serverURL, credentials: nil, session: session)
        let password = Self.generateRandomPassword()
        let ticket = needed.challenge.ticket
        var passkeyUnlock: (credentialId: Data, prf: Data)?
        let signedIn: (credentials: RelayCredentials, username: String)
        do {
            switch input {
            case .code(let code):
                signedIn = try await api.completeTwoStep(ticket: ticket, answer: .code(code), devicePassword: password)
            case .pin(let pin):
                signedIn = try await AccountPasswordKey.checking(
                    pin, salt: needed.challenge.pinSalt, legacy: needed.challenge.pinLegacy,
                    evaluate: { try await api.evaluateTwoStepPin(ticket: ticket, blinded: $0) }
                ) { proof in
                    try await api.completeTwoStep(ticket: ticket, answer: .pin(proof), devicePassword: password)
                }
            case .passkey:
                let options = try await api.twoStepPasskeyOptions(ticket: ticket)
                let assertion = try await passkeys.assert(challenge: options.challenge)
                guard options.credentialIds.contains(assertion.credentialId) else {
                    throw PasskeyError.failed("That passkey belongs to a different account.")
                }
                if let prf = assertion.prfOutput { passkeyUnlock = (assertion.credentialId, prf) }
                signedIn = try await api.completeTwoStep(ticket: ticket, answer: .passkey(
                    credentialId: assertion.credentialId, clientDataJSON: assertion.clientDataJSON,
                    authenticatorData: assertion.authenticatorData, signature: assertion.signature,
                    userHandle: assertion.userHandle
                ), devicePassword: password)
            }
        } catch RelayAPIError.http(401, let message) {
            throw TwoStepFailedError(expired: message.contains("expired"))
        } catch RelayAPIError.http(409, _) {
            throw PasskeyError.failed("This account has reached its device limit. Unlink a device first.")
        }
        let service = try await startSignedIn(signedIn, password: password, email: needed.email, supabaseUserId: needed.supabaseUserId)
        if let phone = needed.phone { UserDefaults.standard.set(phone, forKey: MessagingService.phoneNumberKey) }
        service.noteSignedIn(username: signedIn.username)
        switch input {
        case .pin(let pin):
            UserDefaults.standard.set(true, forKey: MessagingService.hasAccountPasswordKey)
            Task {
                await service.setAccountStorageKey(password: pin)
                await service.restoreAccountStorage()
            }
        case .passkey:
            if let passkeyUnlock {
                Task { await service.restoreAccountStorage(passkeyCredentialId: passkeyUnlock.credentialId, prfOutput: passkeyUnlock.prf) }
            }
        case .code:
            break
        }
        offerPasskeyIfNeeded(service)
    }

    // MARK: Phone sign-in

    enum PhoneSignInResult {
        case signedIn
        /// No account has the number: pick a username and call `signUpWithPhone`.
        case newAccount(signupTicket: String)
    }

    struct PhoneCodeError: LocalizedError {
        var errorDescription: String? { "That code is wrong or has expired. Check the latest text, or send a new code." }
    }

    /// Texts a sign-in code to `phone` (E.164).
    func requestPhoneCode(_ phone: String) async throws {
        let api = RelayAPIClient(baseURL: RelayConfig.serverURL, credentials: nil, session: session)
        try await AppAttest.requestPhoneCode(phone, api: api)
    }

    /// Checks the texted code. Throws `TwoStepNeededError` if the account wants
    /// its second step.
    func signInWithPhone(_ phone: String, code: String) async throws -> PhoneSignInResult {
        let api = RelayAPIClient(baseURL: RelayConfig.serverURL, credentials: nil, session: session)
        let password = Self.generateRandomPassword()
        let outcome: PhoneSignInOutcome
        do {
            outcome = try await api.signInWithPhone(phone: phone, code: code, devicePassword: password)
        } catch RelayAPIError.http(401, _) {
            throw PhoneCodeError()
        } catch RelayAPIError.http(409, _) {
            throw PasskeyError.failed("This account has reached its device limit. Unlink a device first.")
        }
        switch outcome {
        case .signedIn(let credentials, let username):
            let service = try await startSignedIn((credentials, username), password: password, email: nil, supabaseUserId: nil)
            UserDefaults.standard.set(phone, forKey: MessagingService.phoneNumberKey)
            service.noteSignedIn(username: username)
            offerPasskeyIfNeeded(service)
            return .signedIn
        case .twoStepRequired(let challenge):
            throw TwoStepNeededError(challenge: challenge, phone: phone)
        case .noAccount(let ticket):
            return .newAccount(signupTicket: ticket)
        }
    }

    /// Creates an account for a verified number.
    func signUpWithPhone(_ phone: String, signupTicket: String, username: String, displayName: String, discoverable: Bool) async throws {
        let api = RelayAPIClient(baseURL: RelayConfig.serverURL, credentials: nil, session: session)
        let password = Self.generateRandomPassword()
        let signedUp: (credentials: RelayCredentials, username: String)
        do {
            signedUp = try await api.signUpWithPhone(
                signupTicket: signupTicket, username: username, devicePassword: password, discoverable: discoverable
            )
        } catch RelayAPIError.http(409, _) {
            throw UsernameTakenError(name: username)
        } catch RelayAPIError.http(401, _) {
            throw TwoStepFailedError(expired: true)
        }
        let service = try await startSignedIn(signedUp, password: password, email: nil, supabaseUserId: nil,
                                              displayName: displayName, newAccount: true)
        UserDefaults.standard.set(phone, forKey: MessagingService.phoneNumberKey)
        service.noteAccountCreated(username: signedUp.username)
        offerRecoveryKey(service)
        offerPasskeyIfNeeded(service)
    }

    /// Saves new device credentials and starts the service.
    private func startSignedIn(
        _ signedIn: (credentials: RelayCredentials, username: String), password: String,
        email: String?, supabaseUserId: String?, displayName: String = "", newAccount: Bool = false
    ) async throws -> MessagingService {
        let serverURL = RelayConfig.serverURL
        let service = try await makeService(credentials: signedIn.credentials, serverURL: serverURL, username: signedIn.username)
        if !displayName.isEmpty { service.setMyDisplayName(displayName) }
        let saved = SavedAccount(
            accountId: signedIn.credentials.accountId, deviceId: signedIn.credentials.deviceId,
            password: password, serverURL: serverURL, username: signedIn.username,
            email: email, supabaseUserId: supabaseUserId
        )
        try keychain.storeSecret(JSONEncoder().encode(saved), for: Self.accountSecretName)
        service.start()
        // Set with the phase so the chat list never draws first.
        if newAccount { showSetup = true }
        phase = .ready(service)
        uploadPushTokenIfReady()
        publishDeviceAuthorizationKeyIfReady()
        publishAccessKeyIfReady()
        Task { try? await service.publishInitialKeys() }
        return service
    }

    /// Every new account gets a recovery key, shown once: the way back in if
    /// the phone, email and passkeys are all gone.
    private func offerRecoveryKey(_ service: MessagingService) {
        recoveryKeyPending = true
        Task { await showNewRecoveryKey(service) }
    }

    private func showNewRecoveryKey(_ service: MessagingService) async {
        defer { recoveryKeyPending = false }
        if let key = try? await service.createRecoveryKey() { newRecoveryKey = key }
    }

    /// Confirms it's the account owner with Face ID and one of the account's
    /// passkeys. Throws if there's no passkey or it's cancelled.
    func confirmWithPasskey() async throws {
        guard case .ready(let service) = phase else { return }
        let ids = try await service.apiClient.passkeys().compactMap { Data(base64URL: $0.id) }
        guard !ids.isEmpty else { throw PasskeyError.failed("This account has no passkeys.") }
        var challenge = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, challenge.count, &challenge)
        let assertion = try await passkeys.assert(challenge: Data(challenge))
        guard ids.contains(assertion.credentialId) else {
            throw PasskeyError.failed("That passkey belongs to a different account.")
        }
    }

    /// Opens a backup this device couldn't, with a passkey's PRF output.
    func unlockBackupWithPasskey() async throws {
        guard case .ready(let service) = phase else { return }
        var challenge = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, challenge.count, &challenge)
        let assertion = try await passkeys.assert(challenge: Data(challenge))
        guard let prf = assertion.prfOutput else {
            throw PasskeyError.failed("This passkey can't unlock backups. Use your recovery key or PIN.")
        }
        await service.restoreAccountStorage(passkeyCredentialId: assertion.credentialId, prfOutput: prf)
    }

    /// Removes the email from the account after a passkey check on the relay.
    /// The relay deletes the Supabase sign-in record and the email token.
    func removeEmail() async throws {
        guard case .ready(let service) = phase else { return }
        let options = try await service.apiClient.emailRemovalOptions()
        let assertion = try await passkeys.assert(challenge: options.challenge)
        guard options.credentialIds.contains(assertion.credentialId) else {
            throw PasskeyError.failed("That passkey belongs to a different account.")
        }
        try await service.apiClient.removeEmail(
            credentialId: assertion.credentialId, clientDataJSON: assertion.clientDataJSON,
            authenticatorData: assertion.authenticatorData, signature: assertion.signature,
            userHandle: assertion.userHandle
        )
        await SignInAuth.shared.signOut()
        UserDefaults.standard.set(false, forKey: MessagingService.emailDiscoverableKey)
        if let data = try? keychain.loadSecret(for: Self.accountSecretName),
           let saved = try? JSONDecoder().decode(SavedAccount.self, from: data) {
            let updated = SavedAccount(
                accountId: saved.accountId, deviceId: saved.deviceId, password: saved.password,
                serverURL: saved.serverURL, username: saved.username, email: nil, supabaseUserId: nil
            )
            try? keychain.storeSecret(JSONEncoder().encode(updated), for: Self.accountSecretName)
        }
        service.accountContactChanged(email: .some(nil))
    }

    /// Creates a passkey for this account and lets it unlock the chat list.
    func createPasskey() async throws {
        guard case .ready(let service) = phase else { return }
        let options = try await service.apiClient.passkeyRegistrationOptions()
        let created = try await passkeys.register(
            challenge: options.challenge, userId: options.userId,
            userName: options.userName, excluding: options.excludeCredentialIds
        )
        try await service.apiClient.registerPasskey(
            credentialId: created.credentialId, clientDataJSON: created.clientDataJSON,
            attestationObject: created.attestationObject, name: UIDevice.current.model
        )
        UserDefaults.standard.set(true, forKey: Self.passkeyPromptDismissedKey)
        shouldOfferPasskey = false
        // Some providers return PRF only on use; ask once more if needed.
        var prf = created.prfOutput
        if prf == nil, let challenge = try? await service.apiClient.passkeyLoginOptions().challenge,
           let assertion = try? await passkeys.assert(challenge: challenge, credentialId: created.credentialId) {
            prf = assertion.prfOutput
        }
        if let prf {
            await service.addPasskeySlot(credentialId: created.credentialId, prfOutput: prf)
        }
    }

    /// Offers a passkey once, after a sign-in that didn't use one.
    private func offerPasskeyIfNeeded(_ service: MessagingService) {
        guard !UserDefaults.standard.bool(forKey: Self.passkeyPromptDismissedKey), !service.isDemoAccount else { return }
        shouldOfferPasskey = true
    }

    func changeUsername(_ newUsername: String) async throws {
        guard case .ready(let service) = phase else { return }
        do {
            try await service.apiClient.updateUsername(newUsername)
        } catch RelayAPIError.http(409, _) {
            throw UsernameTakenError(name: newUsername)
        }
        // Recipients read our username from the sender certificate.
        service.invalidateSenderCertificate()
        if let data = try? keychain.loadSecret(for: Self.accountSecretName),
           let saved = try? JSONDecoder().decode(SavedAccount.self, from: data) {
            let updated = SavedAccount(
                accountId: saved.accountId, deviceId: saved.deviceId,
                password: saved.password, serverURL: saved.serverURL,
                username: newUsername, email: saved.email,
                supabaseUserId: saved.supabaseUserId
            )
            try? keychain.storeSecret(JSONEncoder().encode(updated), for: Self.accountSecretName)
        }
        let oldUsername = service.username
        service.username = newUsername
        service.noteUsernameChanged(from: oldUsername, to: newUsername)
    }

    enum UsernameAvailability: Equatable {
        case available
        case taken
        /// The relay couldn't be reached, so availability is unknown.
        case unknown
    }

    /// Whether a relay account already uses this username.
    func checkUsername(_ username: String) async -> UsernameAvailability {
        let api = RelayAPIClient(baseURL: RelayConfig.serverURL, credentials: nil, session: session)
        do {
            // Answers yes/no only; no account id comes back.
            return try await api.usernameAvailable(username) ? .available : .taken
        } catch {
            return .unknown  // network trouble; registration still gates it
        }
    }

    /// Returns true if no relay account exists with this username yet (or the
    /// relay couldn't be reached). Prefer `checkUsername(_:)` for UI.
    func checkUsernameAvailable(_ username: String) async -> Bool {
        await checkUsername(username) != .taken
    }

    /// 32 random bytes, hex-encoded.
    private static func generateRandomPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func register(serverURL: URL, username: String, supabaseAccessToken: String? = nil, displayName: String, password: String, accountPassword: String? = nil, supabaseUserId: String? = nil) async throws {
        let api = RelayAPIClient(baseURL: serverURL, credentials: nil, session: session)

        let credentials: RelayCredentials
        do {
            // The relay takes the email only from a Supabase-verified token,
            // never from the client, so nobody can register someone else's.
            let proof: AccountPasswordProof? = if let accountPassword, !accountPassword.isEmpty {
                try await AccountPasswordKey.proof(for: accountPassword)
            } else {
                nil
            }
            credentials = try await api.register(username: username, supabaseAccessToken: supabaseAccessToken, password: password, accountPassword: proof)
        } catch RelayAPIError.http(status: 409, _) {
            throw UsernameTakenError(name: username, hint: " Choose a different username.")
        } catch {
            throw SetupError(step: "Create relay account (\(serverURL.host ?? serverURL.absoluteString))", underlying: error)
        }

        let service: MessagingService
        do {
            service = try await makeService(credentials: credentials, serverURL: serverURL, username: username)
        } catch {
            throw SetupError(step: "Open local storage", underlying: error)
        }
        service.setMyDisplayName(displayName)

        let saved = SavedAccount(
            accountId: credentials.accountId,
            deviceId: credentials.deviceId,
            password: password,
            serverURL: serverURL,
            username: username,
            email: nil,
            supabaseUserId: supabaseUserId
        )
        try keychain.storeSecret(JSONEncoder().encode(saved), for: Self.accountSecretName)
        service.start()
        phase = .ready(service)
        service.noteAccountCreated(username: username)
        showSetup = true
        showPhoneOnboarding = true
        if let accountPassword, !accountPassword.isEmpty {
            UserDefaults.standard.set(true, forKey: MessagingService.hasAccountPasswordKey)
            Task { await service.setAccountStorageKey(password: accountPassword) }
        }
        uploadPushTokenIfReady()
        publishDeviceAuthorizationKeyIfReady()
        publishAccessKeyIfReady()
        // Prekey publication runs in the background; PreKeyMaintainer retries on
        // connect.
        Task {
            try? await service.publishInitialKeys()
        }
    }

    /// App Review: signs in to a demo account with the review code.
    func demoSignIn(serverURL: URL, code: String) async throws {
        let api = RelayAPIClient(baseURL: serverURL, credentials: nil, session: session)
        let (credentials, username): (RelayCredentials, String)
        do {
            (credentials, username) = try await api.demoSignIn(code: code.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch RelayAPIError.http(status: 401, _) {
            struct CodeError: LocalizedError {
                var errorDescription: String? { "That review code isn't valid." }
            }
            throw CodeError()
        } catch {
            throw SetupError(step: "Review sign-in", underlying: error)
        }
        let service: MessagingService
        do {
            service = try await makeService(credentials: credentials, serverURL: serverURL, username: username)
        } catch {
            throw SetupError(step: "Open local storage", underlying: error)
        }
        let saved = SavedAccount(
            accountId: credentials.accountId, deviceId: credentials.deviceId,
            password: credentials.password, serverURL: serverURL,
            username: username, email: nil, supabaseUserId: nil
        )
        try keychain.storeSecret(JSONEncoder().encode(saved), for: Self.accountSecretName)
        service.isDemoAccount = true
        UserDefaults.standard.set(true, forKey: MessagingService.demoAccountKey)
        service.start()
        phase = .ready(service)
        uploadPushTokenIfReady()
        publishDeviceAuthorizationKeyIfReady()
        publishAccessKeyIfReady()
        Task { try? await service.publishInitialKeys() }
    }

    /// The email address this account signed up or recovered with, if known.
    var accountEmail: String? {
        guard let data = try? keychain.loadSecret(for: Self.accountSecretName),
              let saved = try? JSONDecoder().decode(SavedAccount.self, from: data)
        else { return nil }
        return saved.email
    }

    /// Email change, step 1: the relay emails a code to the new address.
    func requestEmailChange(to newEmail: String) async throws {
        guard case .ready(let service) = phase else { return }
        try await service.apiClient.requestEmailChangeCode(newEmail)
    }

    /// Step 2: confirms the code, then re-keys the relay's email lookup (used for
    /// recovery and, if enabled, discovery by email).
    func confirmEmailChange(newEmail: String, code: String) async throws {
        guard case .ready(let service) = phase else { return }
        let ticket: RelayAPIClient.SignInTicket
        do {
            ticket = try await service.apiClient.verifyEmailCode(newEmail, code: code)
        } catch {
            struct CodeError: LocalizedError {
                var errorDescription: String? { "That code is wrong or has expired. Check the latest email, or request a new code." }
            }
            throw CodeError()
        }
        do {
            try await service.apiClient.updateEmail(supabaseAccessToken: ticket.token)
        } catch RelayAPIError.http(status: 409, _) {
            struct InUseError: LocalizedError {
                var errorDescription: String? { "That email address belongs to another Relay account." }
            }
            throw InUseError()
        } catch RelayAPIError.http(status: 403, _) {
            struct OwnerError: LocalizedError {
                var errorDescription: String? { "That code was for a different account. Request a new code and try again." }
            }
            throw OwnerError()
        }
        if let data = try? keychain.loadSecret(for: Self.accountSecretName),
           let saved = try? JSONDecoder().decode(SavedAccount.self, from: data) {
            let updated = SavedAccount(
                accountId: saved.accountId, deviceId: saved.deviceId,
                password: saved.password, serverURL: saved.serverURL,
                username: saved.username, email: ticket.email.isEmpty ? newEmail : ticket.email,
                supabaseUserId: saved.supabaseUserId
            )
            try? keychain.storeSecret(JSONEncoder().encode(updated), for: Self.accountSecretName)
        }
        // Contacts shown the old address get the new one.
        service.accountContactChanged(email: .some(ticket.email.isEmpty ? newEmail : ticket.email))
    }

    enum LinkingError: LocalizedError {
        case timedOut
        case unauthenticated
        case declined
        var errorDescription: String? {
            switch self {
            case .declined:
                return "Linking was cancelled. Nothing was added to this device."
            case .timedOut:
                return "Timed out waiting for the other device. Make sure both devices are online, then try again."
            case .unauthenticated:
                return "Couldn't verify the linking response came from your account. For your security, linking was cancelled. Try again."
            }
        }
    }

    /// Reversed linking, new-device step 1: creates a provisioning session on the
    /// relay and returns the QR string for the primary to scan, plus an ephemeral
    /// key pair the caller keeps in memory for step 2.
    func beginDeviceLinking() async throws -> (qr: String, sessionId: String, ephemeral: ProvisioningCipher.EphemeralKeyPair) {
        let api = RelayAPIClient(baseURL: RelayConfig.serverURL, credentials: nil, session: session)
        let ephemeral = ProvisioningCipher.EphemeralKeyPair()
        let info: ProvisioningSession
        do {
            info = try await api.createProvisioningSession()
        } catch {
            throw SetupError(step: "Start device linking", underlying: error)
        }
        let qrPayload = LinkQRPayload(
            sessionId: info.sessionId,
            ephemeralPublicKey: ephemeral.publicKey,
            serverURL: RelayConfig.serverURL.absoluteString,
            deviceName: DeviceModel.current
        )
        let qr = String(data: try JSONEncoder().encode(qrPayload), encoding: .utf8) ?? ""
        return (qr, info.sessionId, ephemeral)
    }

    /// Step 2: polls until the primary provisions, installs the shared account
    /// identity and credentials, then boots. Throws on timeout.
    func completeDeviceLinking(sessionId: String, ephemeral: ProvisioningCipher.EphemeralKeyPair) async throws {
        let api = RelayAPIClient(baseURL: RelayConfig.serverURL, credentials: nil, session: session)
        let deadline = Date().addingTimeInterval(600)  // session lifetime
        var blob: Data?
        while Date() < deadline {
            if let b = try await api.fetchProvisioningBlob(sessionId: sessionId) {
                blob = b
                break
            }
            try await Task.sleep(for: .seconds(2))
        }
        guard let blob else { throw LinkingError.timedOut }

        let payload: LinkProvisioningPayload
        do {
            let plaintext = try ProvisioningCipher.open(blob, ephemeralPrivateKey: ephemeral.privateKey)
            payload = try JSONDecoder().decode(LinkProvisioningPayload.self, from: plaintext)
        } catch {
            throw SetupError(step: "Decrypt provisioning payload", underlying: error)
        }

        // Verify the primary's signature over the session/ephemeral/credentials
        // transcript before adopting the identity. This rejects a replayed or
        // substituted provisioning blob.
        guard let signature = payload.signature,
              ProvisioningSignature.verify(
                signature,
                sessionId: sessionId,
                recipientEphemeralPublicKey: ephemeral.publicKey,
                accountId: payload.accountId,
                deviceId: payload.deviceId,
                password: payload.password,
                identityKeyPair: payload.identityKeyPair
              )
        else {
            throw SetupError(step: "Verify provisioning signature", underlying: LinkingError.unauthenticated)
        }

        // The signature only proves the payload is self-consistent: anyone who
        // saw the QR could have sent their own account first. The user checks
        // it's their username before anything is installed.
        let joined = await withCheckedContinuation { continuation in
            linkConfirmation = LinkConfirmation(username: payload.username ?? "") {
                continuation.resume(returning: $0)
            }
        }
        linkConfirmation = nil
        guard joined else { throw LinkingError.declined }

        // Install the shared identity before opening storage/service so the Keychain
        // never generates a fresh identity for this device.
        do {
            // Keychain items survive sign-out and app deletion, so replace any identity
            // left by an earlier install.
            try keychain.installProvisionedIdentity(payload.identityKeyPair, replacingExisting: true)
        } catch {
            throw SetupError(step: "Install account identity", underlying: error)
        }

        let credentials = RelayCredentials(
            accountId: payload.accountId,
            deviceId: payload.deviceId,
            password: payload.password
        )
        let service: MessagingService
        do {
            service = try await makeService(credentials: credentials, serverURL: RelayConfig.serverURL, username: payload.username)
        } catch {
            throw SetupError(step: "Open local storage", underlying: error)
        }
        let saved = SavedAccount(
            accountId: credentials.accountId,
            deviceId: credentials.deviceId,
            password: credentials.password,
            serverURL: RelayConfig.serverURL,
            username: payload.username,
            email: nil,
            supabaseUserId: nil
        )
        try keychain.storeSecret(JSONEncoder().encode(saved), for: Self.accountSecretName)
        // This device has the account's shared identity, so its safety numbers are
        // verifiable; suppress the re-link nudge.
        UserDefaults.standard.set(true, forKey: Self.identityProvisionedKey)
        if let chatListKey = payload.chatListKey {
            // The message history is restored from the backup once connected.
            await service.adoptLinkedChatListKey(chatListKey)
        }
        if !payload.peers.isEmpty {
            service.importConversationStubs(payload.peers.map { (account: $0.account, username: $0.username) })
        }
        if let historyId = payload.historyId,
           let historyKey = payload.historyKey,
           let historyDigest = payload.historyDigest {
            await service.importHistoryBlob(attachmentId: historyId, key: historyKey, digest: historyDigest)
        }
        service.start()
        // Confirm the link in the new device's Relay chat too.
        service.postRelayNotice("This device was just linked to your Relay account.")
        phase = .ready(service)
        uploadPushTokenIfReady()
        publishDeviceAuthorizationKeyIfReady()
        publishAccessKeyIfReady()
        Task { try? await service.publishInitialKeys() }
    }

    /// Forgets the credentials and deletes local history and session state.
    /// With `removeFromServer` this device is first removed from the account on
    /// the relay so it doesn't keep collecting messages; that step is capped at a
    /// few seconds so being offline never blocks sign-out. Pass false when the
    /// device or account is already gone (remote wipe, account deletion).
    func handleRemovedFromAccount() {
        if case .ready(let service) = phase { service.shutDown() }
        removedFromAccount = true
    }

    func signOut(removeFromServer: Bool = true, remoteWipe: Bool = false) {
        VoicePlaybackCenter.shared.stop()
        // An emergency wipe also takes the backup key out of iCloud Keychain.
        if remoteWipe { ICloudBackupKey.deleteAll() }
        removedFromAccount = false
        guard removeFromServer, case .ready(let service) = phase else {
            finishSignOut()
            return
        }
        Task { @MainActor in
            let removal = Task { try await service.removeThisDeviceFromServer() }
            let timeout = Task { try? await Task.sleep(for: .seconds(6)); removal.cancel() }
            _ = try? await removal.value
            timeout.cancel()
            finishSignOut()
        }
    }

    private func finishSignOut() {
        if case .ready(let service) = phase {
            service.shutDown()
        }
        // The identity key outlives app deletion in the Keychain; drop it (and
        // the database key, whose database is deleted below) so the next account
        // starts clean.
        try? keychain.wipeAllSecrets()
        try? keychain.deleteSecret(for: Self.accountSecretName)
        wipeLocalFiles()
        // Clear App Group share state so the next account doesn't inherit
        // conversations, avatars or badge count in the share sheet, widgets and Siri.
        ShareBridge.clearAll()
        // The sign-in session goes before the sign-in screen appears: that
        // screen reuses a stored session to sign straight back in, which
        // after a sign-out failed with a confusing "Sign In Failed".
        Task {
            await SignInAuth.shared.signOut()
            phase = .onboarding
        }
    }

    /// Clears only the relay credentials and local database, keeping the Supabase
    /// session, so the user can re-register after a relay reset without signing
    /// in again.
    func signOutRelayOnly() {
        if case .ready(let service) = phase {
            service.shutDown()
        }
        try? keychain.wipeAllSecrets()
        try? keychain.deleteSecret(for: Self.accountSecretName)
        wipeLocalFiles()
        ShareBridge.clearAll()
        phase = .onboarding
    }

    // MARK: - Relay PIN lock (AppLock's database)

    var keychainStore: KeychainSecureStore { keychain }

    private func savedAccount() -> SavedAccount? {
        guard let data = try? keychain.loadSecret(for: Self.accountSecretName) else { return nil }
        return try? JSONDecoder().decode(SavedAccount.self, from: data)
    }

    private func savedCredentials(_ saved: SavedAccount) -> RelayCredentials {
        RelayCredentials(accountId: saved.accountId, deviceId: saved.deviceId, password: saved.password)
    }

    /// Stops the service and closes the database behind the PIN screen.
    func closeForLock() {
        if case .ready(let service) = phase {
            service.shutDown()
            // enterBackground only waits on a ready service, and this one no
            // longer is: keep running until its database work is done, or iOS
            // suspends the app holding the database lock and kills it.
            let task = UIApplication.shared.beginBackgroundTask(withName: "relay-pin-lock")
            Task {
                await service.waitForInFlightProcessing()
                if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            }
        }
        VoicePlaybackCenter.shared.stop()
        phase = .pinLocked
    }

    /// Message text kept outside the encrypted database: previews for Siri and
    /// notifications, the Watch, the share sheet and widgets, Spotlight and
    /// Siri suggestions, delivered notifications and temporary media. The
    /// service writes them again once it runs.
    func clearPlaintextCopies() {
        SiriPreviewCache.wipe()
        WatchBridge.shared.clear()
        ShareBridge.clearAll()
        INInteraction.deleteAll(completion: nil)
        SpotlightIndexer.deindexAll()
        TempMediaFiles.sweep()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    /// Removes everything the previous account left on disk: the database,
    /// cached attachment ciphertext, and this app's preferences.
    private func wipeLocalFiles() {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(at: Self.databaseURL(suffix: suffix))
        }
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupId) {
            try? FileManager.default.removeItem(at: container.appendingPathComponent("attachments", isDirectory: true))
        }
        if let bundleId = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleId)
        }
        DebugLogSetting.apply()
        ChatFolderStore.shared.reload()
        CallLinkStore.shared.clearAll()
        MyStickerStore.shared.wipe()
        SiriPreviewCache.wipe()
        WatchBridge.shared.clear()
        // Traces the OS keeps outside the app's files: Siri/share-sheet donations,
        // Spotlight entries and delivered notifications.
        INInteraction.deleteAll(completion: nil)
        SpotlightIndexer.deindexAll()
        ShareBridge.clearAll()
        TempMediaFiles.sweep()
        PanicModeManager.shared.wipe()
        Supporter.shared.resetAccount()
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
    }

    /// In the App Group container so the NSE can share it.
    /// The database and cached attachments stay out of iCloud and computer
    /// backups. Their key never leaves this iPhone (Keychain, ThisDeviceOnly),
    /// so a backed-up copy could never be opened anyway; it would only carry
    /// ciphertext of every message off the phone. Set at each launch, since
    /// a restore or migration can clear it.
    static func excludeMessageDataFromBackup() {
        var urls = [databaseURL()]
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) {
            urls.append(container.appendingPathComponent("attachments", isDirectory: true))
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        for var url in urls where FileManager.default.fileExists(atPath: url.path) {
            try? url.setResourceValues(values)
        }
    }

    /// The one database location, shared with the NSE (RelayStore).
    private static func databaseURL(suffix: String = "") -> URL {
        RelayStore.databaseURL(appGroupId: appGroupId, suffix: suffix)
    }

    // MARK: - Errors

    struct SetupError: LocalizedError {
        let step: String
        let underlying: Error
        var errorDescription: String? {
            "\(step): \(Self.describe(underlying))"
        }

        private static func describe(_ error: Error) -> String {
            if let urlErr = error as? URLError {
                switch urlErr.code {
                case .notConnectedToInternet:   return "No internet connection."
                case .cannotConnectToHost:      return "Cannot connect to server. Is it reachable?"
                case .timedOut:                 return "Connection timed out."
                case .serverCertificateUntrusted,
                     .serverCertificateHasUnknownRoot,
                     .serverCertificateNotYetValid,
                     .serverCertificateHasBadDate:
                    return "TLS certificate error — the server certificate is not trusted."
                default:
                    return urlErr.localizedDescription
                }
            }
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func makeService(credentials: RelayCredentials, serverURL: URL, username: String?) async throws -> MessagingService {
        let dbPath = Self.databaseURL().path
        let kc = keychain
        // SE key derivation + SQLCipher open can take 150-400ms on device; keep it
        // off the main thread.
        let storage: SecureStore = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(with: Result { try SecureStore(path: dbPath, keychain: kc) })
            }
        }
        Self.excludeMessageDataFromBackup()
        return try MessagingService(
            credentials: credentials,
            serverURL: serverURL,
            username: username,
            storage: storage,
            keychain: keychain,
            session: session
        )
    }
}

// MARK: - AppLock's database

extension AppModel: AppLockDatabase {
    var isOpen: Bool { isReady }

    var isClosedForLock: Bool {
        if case .pinLocked = phase { return true }
        return false
    }

    /// The right PIN put the key back: open the database as at launch.
    func reopenAfterUnlock() async {
        phase = .loading
        await boot()
    }

    /// The distress PIN (or a key the relay deleted): erase this device and
    /// land on the sign-up screen. Nothing is asked of the relay here.
    func wipe() {
        removedFromAccount = false
        finishSignOut()
    }

    /// The relay client while no service runs (the database is locked): the
    /// saved account's credentials, signed with the device key, over the tunnel.
    func lockedRelay() -> (any PinGuardRelay)? {
        guard let saved = savedAccount() else { return nil }
        let credentials = savedCredentials(saved)
        let api = RelayAPIClient(baseURL: saved.serverURL, credentials: credentials, session: session,
                                 signer: DeviceAuthSigner(keychain: keychain))
        return RelayPinGuard(api: api, keychain: keychain, credentials: credentials)
    }

    func openRelay() -> (any PinGuardRelay)? {
        guard case .ready(let service) = phase else { return nil }
        return RelayPinGuard(api: service.apiClient, keychain: keychain, credentials: service.credentials)
    }
}
