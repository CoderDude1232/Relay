//
//  AppLock.swift
//  AppLock
//
//  Everything that locks Relay, in one place (docs/DISTRESS_PIN_PLAN.md):
//
//  - The Relay PIN lock.
//    - Ask: whenever Relay leaves the screen, the database closes and nothing
//      readable is left outside it; its PIN is needed to come back. Checked on
//      this iPhone (PBKDF2, an enclave key agreement, backoff); the key stays.
//    - Forget: the same, and the database key is deleted too (the sealed copy
//      stays, SecureStorage/PinLock.swift). The relay answers the PIN without
//      seeing it and deletes its half after 10 wrong ones, so "forgetting the
//      PIN" erases the messages.
//    iOS doesn't tell a suspended app that the phone locked, so both modes
//    lock when Relay goes to the background (not during a call).
//  - The distress PIN, checked first, before anything goes to the relay: it
//    deletes the relay's key, sends the emergency wipe to every device and
//    erases this one, ending on the sign-up screen.
//  - The Face ID screen lock, after Relay has been away for the chosen time.
//  - The Panic Mode control (Control Center / Lock Screen), which hides chats
//    again.
//
//  Views and RelayApp read `state` and forward lifecycle events; the order of
//  closing the database, forgetting the key and clearing copies lives here.
//

import CryptoKit
import Foundation
import Observation
import SecureStorage

public enum PinLockMode: String, CaseIterable, Identifiable, Sendable {
    case off, ask, forget
    public var id: String { rawValue }
}

public enum UnlockResult: Equatable, Sendable {
    case unlocked
    case wrong(attemptsLeft: Int?)
    case waitUntil(Date)
    case needsInternet
    /// The relay no longer has the key: the messages here can't be opened.
    case erased
    case failed(String)
    /// Face ID didn't unlock (cancelled, failed, or already asking).
    case cancelled
}

/// UserDefaults keys the lock's settings live under (Settings writes them
/// through @AppStorage).
public enum AppLockDefaults {
    public static let pinLockMode = "relay.pinLock.mode"
    public static let screenLockEnabled = "relay.screenLockEnabled"
    /// Seconds away before the screen lock comes back; 60 when unset.
    public static let screenLockTimeout = "relay.screenLockTimeout"
    public static let defaultScreenLockTimeout = 60
}

@MainActor
@Observable
public final class AppLock {

    public enum Lock: Hashable, Sendable {
        /// The Relay PIN screen, closing the database per the mode.
        case pin
        /// The Face ID screen lock.
        case screen
        /// Panic Mode's hidden chats, hidden again.
        case hiddenChats
    }

    public enum Key: Sendable {
        case pin(String)
        case biometrics
    }

    public struct State: Equatable, Sendable {
        /// The PIN screen is up.
        public var pinLocked: Bool
        /// The Face ID lock screen is up.
        public var screenLocked: Bool
        /// Face ID is being asked.
        public var authenticating: Bool
        public var isOpen: Bool { !pinLocked && !screenLocked }
    }

    public private(set) var mode: PinLockMode
    public private(set) var hasDistressPin: Bool
    public private(set) var pinLocked: Bool { didSet { present() } }
    public private(set) var screenLocked: Bool { didSet { present() } }
    public private(set) var isAuthenticating = false { didSet { present() } }

    public var state: State {
        State(pinLocked: pinLocked, screenLocked: screenLocked, authenticating: isAuthenticating)
    }

    // MARK: Seams

    @ObservationIgnored public weak var database: (any AppLockDatabase)?
    @ObservationIgnored public weak var presenter: (any AppLockPresenter)?
    @ObservationIgnored public weak var hiddenChats: (any HiddenChats)?
    @ObservationIgnored private let keychain: any AppLockKeychain
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let authenticator: any DeviceOwnerAuthenticator
    @ObservationIgnored private let panicControlRequestedAt: @MainActor () -> TimeInterval
    @ObservationIgnored private let now: () -> Date

    // MARK: Lifecycle bookkeeping

    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var lastPanicControl: TimeInterval = 0
    /// After coming back, before Face ID is asked.
    @ObservationIgnored let screenPromptDelay: Duration
    /// How long the distress PIN waits on the relay before erasing anyway.
    @ObservationIgnored let distressRelayTimeout: Duration

    // Keychain items (the shared Keychain service, so a full wipe removes them).
    enum Item {
        /// The "ask" mode check (see makeCheck).
        static let pinCheck = "pin-lock.pin-check"
        /// The distress PIN's check, the same way.
        static let distressCheck = "pin-lock.distress-check"
        static let failures = "pin-lock.failures"
        static let lockedUntil = "pin-lock.locked-until"
    }

    /// Wrong PINs allowed before backoff ("ask" mode), then 30 s doubling to an hour.
    static let freeAttempts = 3
    static let baseLockout: TimeInterval = 30
    static let maxLockout: TimeInterval = 3600

    public init(
        keychain: any AppLockKeychain,
        defaults: UserDefaults = .standard,
        authenticator: any DeviceOwnerAuthenticator,
        panicControlRequestedAt: @escaping @MainActor () -> TimeInterval = { 0 },
        now: @escaping () -> Date = Date.init,
        screenPromptDelay: Duration = .milliseconds(200),
        distressRelayTimeout: Duration = .seconds(6)
    ) {
        self.keychain = keychain
        self.defaults = defaults
        self.authenticator = authenticator
        self.panicControlRequestedAt = panicControlRequestedAt
        self.now = now
        self.screenPromptDelay = screenPromptDelay
        self.distressRelayTimeout = distressRelayTimeout
        let mode = PinLockMode(rawValue: defaults.string(forKey: AppLockDefaults.pinLockMode) ?? "") ?? .off
        self.mode = mode
        // Every launch starts locked: the last session may have ended anywhere.
        pinLocked = mode != .off
        // Start locked on a cold launch so a launching link or notification
        // can't land before unlock.
        screenLocked = defaults.bool(forKey: AppLockDefaults.screenLockEnabled)
        hasDistressPin = false
        hasDistressPin = (try? keychain.loadSecret(for: Item.distressCheck)) != nil
        lastPanicControl = panicControlRequestedAt()
    }

    private var screenLockEnabled: Bool { defaults.bool(forKey: AppLockDefaults.screenLockEnabled) }
    private var screenLockTimeout: Int {
        defaults.object(forKey: AppLockDefaults.screenLockTimeout) as? Int ?? AppLockDefaults.defaultScreenLockTimeout
    }

    private func present(force: Bool = false) {
        presenter?.present(state, force: force)
    }

    // MARK: - Lifecycle events

    /// A window scene is on screen: put the shield up, and ask for Face ID
    /// right away on a cold launch with the screen lock on.
    public func sceneDidAppear() {
        present(force: true)
        guard screenLocked, !isAuthenticating else { return }
        isAuthenticating = true
        Task { await finishScreenAuthentication() }
    }

    /// Relay is about to leave the screen (or be covered by Control Center, a
    /// notification, Face ID). The app-switcher snapshot comes right after.
    public func willResignActive() {
        presenter?.obscure()
        if screenLockEnabled { backgroundedAt = now() }
    }

    /// Back on screen.
    public func didBecomeActive() {
        presenter?.unobscure()
        lock(.hiddenChats)
        guard screenLockEnabled, !screenLocked else { return }
        let elapsed = backgroundedAt.map { now().timeIntervalSince($0) } ?? .infinity
        if elapsed >= Double(screenLockTimeout) { lock(.screen) }
    }

    /// Relay left the screen. Locks before anything else runs in the
    /// background, so nothing opens the database behind the lock.
    public func didEnterBackground(inCall: Bool) {
        guard !inCall else { return }
        lock(.pin)
    }

    /// The Panic Mode control fired while Relay was running (its Darwin
    /// notification).
    public func panicControlFired() {
        lock(.hiddenChats)
    }

    /// Asked before the database opens at launch: false while the PIN has to
    /// come first (the key was forgotten, or Ask mode's every launch).
    public func mayOpenDatabase() -> Bool {
        if (try? keychain.isDatabaseKeyForgotten()) == true {
            if mode != .off { pinLocked = true }
            return false
        }
        // "Ask" mode: nothing opens until the PIN is entered (every launch
        // starts locked), so a background launch leaves the database shut.
        if mode == .ask, pinLocked { return false }
        return true
    }

    // MARK: - Locking

    public func lock(_ lock: Lock) {
        switch lock {
        case .pin:
            lockPin()
        case .screen:
            screenLocked = true
            Task {
                try? await Task.sleep(for: screenPromptDelay)
                guard screenLocked, !isAuthenticating else { return }
                isAuthenticating = true
                await finishScreenAuthentication()
            }
        case .hiddenChats:
            // Catches a control press that happened while Relay was suspended,
            // once per press.
            let requested = panicControlRequestedAt()
            guard requested > lastPanicControl else { return }
            lastPanicControl = requested
            hiddenChats?.lockHiddenChats()
        }
    }

    private func lockPin() {
        guard mode != .off else { return }
        let isOpen = database?.isOpen == true
        if mode == .forget, isOpen {
            do {
                try closeForgettingKey()
            } catch {
                // No sealed copy to come back from: never delete the key then.
                return
            }
        } else if mode == .ask, isOpen {
            closeKeepingKey()
        }
        pinLocked = true
    }

    /// "Forget messages on lock": stops the service, deletes the database key
    /// (the sealed copy stays) and every plaintext copy outside the database.
    private func closeForgettingKey() throws {
        // Checked first: never stop the app over a key it can't forget safely.
        guard try keychain.hasSealedDatabaseKey() else { throw PinLockError.notSealed }
        database?.closeForLock()
        try keychain.forgetDatabaseKey()
        database?.clearPlaintextCopies()
    }

    /// "Ask" mode: the database closes and nothing readable is left outside it
    /// or in memory, but the key stays, so the right PIN opens it again without
    /// the relay. (A full extraction of an unlocked phone can still use the
    /// key; only Forget mode stops that.)
    private func closeKeepingKey() {
        database?.closeForLock()
        database?.clearPlaintextCopies()
    }

    // MARK: - Unlocking

    public func unlock(_ key: Key) async -> UnlockResult {
        switch key {
        case .pin(let pin): await unlock(pin: pin)
        case .biometrics: await unlockWithBiometrics()
        }
    }

    private func unlockWithBiometrics() async -> UnlockResult {
        guard !isAuthenticating else { return .cancelled }
        isAuthenticating = true
        return await finishScreenAuthentication() ? .unlocked : .cancelled
    }

    @discardableResult
    private func finishScreenAuthentication() async -> Bool {
        let ok = await authenticator.authenticate(reason: "Unlock Relay")
        isAuthenticating = false
        if ok { screenLocked = false }
        return ok
    }

    private func unlock(pin: String) async -> UnlockResult {
        if await matchesDistress(pin) {
            await performDistress()
            return .unlocked
        }
        switch mode {
        case .off:
            pinLocked = false
            return .unlocked
        case .ask:
            let result = await unlockAsk(pin)
            if result == .unlocked, let database, database.isClosedForLock {
                await database.reopenAfterUnlock()
            }
            return result
        case .forget:
            return await unlockForget(pin)
        }
    }

    private func unlockAsk(_ pin: String) async -> UnlockResult {
        if let until = currentLockout() { return .waitUntil(until) }
        let stored = try? keychain.loadSecret(for: Item.pinCheck)
        guard await matches(pin, check: stored) else {
            if let until = recordFailure() { return .waitUntil(until) }
            return .wrong(attemptsLeft: nil)
        }
        resetFailures()
        if let stored, Self.isOlderCheck(stored) {
            // Made before checks were tied to the Secure Enclave: replace it.
            Task { if let check = try? await makeCheck(pin) { try? keychain.storeSecret(check, for: Item.pinCheck) } }
        }
        pinLocked = false
        return .unlocked
    }

    private func unlockForget(_ pin: String) async -> UnlockResult {
        guard let relay = database?.lockedRelay(),
              let stored = try? keychain.sealedDatabaseKey() else {
            return .failed("Relay couldn't find its locked data.")
        }
        let blinded: PinLockCrypto.Blinded
        do {
            let stretched = try await Self.offMain { try PinLockCrypto.stretch(pin: pin, salt: stored.salt) }
            blinded = try PinLockCrypto.blind(stretched: stretched)
        } catch {
            return .failed("Relay couldn't check the PIN.")
        }
        let answer: PinGuardAnswer
        do {
            answer = try await relay.evaluate(blinded: blinded.element)
        } catch {
            return .needsInternet
        }
        switch answer {
        case .noKey, .exhausted:
            // The relay's half is gone, so nothing here can be opened again.
            database?.wipe()
            pinLocked = false
            return .erased
        case .evaluated(let evaluated, let attemptsLeft):
            do {
                let output = try PinLockCrypto.unblind(blinded, evaluated: evaluated)
                let keys = PinLockCrypto.keys(oprfOutput: output, deviceSecret: try keychain.pinLockDeviceSecret(),
                                              salt: stored.salt)
                do {
                    try keychain.restoreSealedDatabaseKey(kek: keys.kek)
                } catch PinLockError.sealedKeyDidNotOpen {
                    return .wrong(attemptsLeft: attemptsLeft)
                }
                // Resets the relay's count; if this fails the next unlock still
                // works, it just starts with fewer attempts.
                let verifier = keys.verifier
                Task { try? await relay.confirm(verifier: verifier) }
                pinLocked = false
                await database?.reopenAfterUnlock()
                return .unlocked
            } catch {
                return .failed("Relay couldn't open its data.")
            }
        }
    }

    // MARK: - Distress

    private func matchesDistress(_ pin: String) async -> Bool {
        await matches(pin, check: try? keychain.loadSecret(for: Item.distressCheck))
    }

    /// Deletes the relay's key and sends the emergency wipe while the Keychain
    /// still holds what they need, then erases this iPhone. Gives the relay a
    /// few seconds; offline, only this iPhone is erased.
    private func performDistress() async {
        if let relay = database?.lockedRelay() {
            let remote = Task {
                try? await relay.deleteKey()
                try? await relay.sendEmergencyWipe()
            }
            let wait = distressRelayTimeout
            let timeout = Task { try? await Task.sleep(for: wait); remote.cancel() }
            _ = await remote.value
            timeout.cancel()
        }
        setMode(.off)
        hasDistressPin = false
        pinLocked = false
        database?.wipe()
    }

    // MARK: - Setting up

    public enum SetupError: LocalizedError, Equatable {
        case sameAsDistress, noService, failed(String)
        public var errorDescription: String? {
            switch self {
            case .sameAsDistress: "The distress PIN must be different from your Relay PIN."
            case .noService: "Relay isn't ready yet. Try again in a moment."
            case .failed(let message): message
            }
        }
    }

    /// Turns the lock on in `mode` with `pin`, or changes the PIN. Forget mode
    /// talks to the relay, so it needs internet.
    public func setUp(mode newMode: PinLockMode, pin: String) async throws {
        guard let relay = database?.openRelay() else { throw SetupError.noService }
        if await matchesDistress(pin) { throw SetupError.sameAsDistress }
        switch newMode {
        case .off:
            try await turnOff()
            return
        case .ask:
            if mode == .forget { try await removeForget(relay: relay) }
            try keychain.storeSecret(try await makeCheck(pin), for: Item.pinCheck)
        case .forget:
            do {
                try await enrolForget(pin: pin, relay: relay)
            } catch {
                // Enrolment replaced the relay's key, so an earlier sealed copy
                // no longer opens. Turn the lock off rather than leave a copy
                // that would look like an erased key at the next unlock.
                try? keychain.removePinLock()
                try? await relay.deleteKey()
                setMode(.off)
                throw error
            }
            try? keychain.deleteSecret(for: Item.pinCheck)
        }
        resetFailures()
        setMode(newMode)
    }

    private func enrolForget(pin: String, relay: any PinGuardRelay) async throws {
        let salt = PinLockCrypto.newSalt()
        let stretched = try await Self.offMain { try PinLockCrypto.stretch(pin: pin, salt: salt) }
        let blinded = try PinLockCrypto.blind(stretched: stretched)
        let evaluated: Data
        do {
            evaluated = try await relay.enrol(blinded: blinded.element)
        } catch {
            throw SetupError.failed("Turning this on needs an internet connection.")
        }
        let output = try PinLockCrypto.unblind(blinded, evaluated: evaluated)
        let keys = PinLockCrypto.keys(oprfOutput: output, deviceSecret: try keychain.pinLockDeviceSecret(), salt: salt)
        let databaseKey = try keychain.databaseKeyBytes()
        let sealed = try PinLockCrypto.seal(databaseKey, with: keys.kek)
        // Never rely on a sealed copy that doesn't open.
        guard try PinLockCrypto.open(sealed, with: keys.kek) == databaseKey else {
            throw SetupError.failed("Relay couldn't lock its data.")
        }
        do {
            try await relay.setVerifier(keys.verifier)
        } catch {
            throw SetupError.failed("Turning this on needs an internet connection.")
        }
        try keychain.storeSealedDatabaseKey(sealed, salt: salt)
    }

    public func turnOff() async throws {
        if mode == .forget, let relay = database?.openRelay() {
            try await removeForget(relay: relay)
        }
        try? keychain.deleteSecret(for: Item.pinCheck)
        resetFailures()
        setMode(.off)
        pinLocked = false
    }

    private func removeForget(relay: any PinGuardRelay) async throws {
        try keychain.removePinLock()
        try? await relay.deleteKey()
    }

    public func setDistressPin(_ pin: String?) async throws {
        guard let pin else {
            try keychain.deleteSecret(for: Item.distressCheck)
            hasDistressPin = false
            return
        }
        if mode == .ask, await matches(pin, check: try? keychain.loadSecret(for: Item.pinCheck)) {
            throw SetupError.sameAsDistress
        }
        try keychain.storeSecret(try await makeCheck(pin), for: Item.distressCheck)
        hasDistressPin = true
    }

    private func setMode(_ newMode: PinLockMode) {
        mode = newMode
        defaults.set(newMode.rawValue, forKey: AppLockDefaults.pinLockMode)
    }

    // MARK: - On-device checks

    /// 2 ‖ salt ‖ tag: PBKDF2 of the PIN, then a key agreement inside this
    /// iPhone's Secure Enclave (KeychainSecureStore.pinCheckTag), so a copy of
    /// the Keychain or a backup can't be used to try PINs anywhere else.
    static let checkVersion: UInt8 = 2

    private func makeCheck(_ pin: String) async throws -> Data {
        let salt = PinLockCrypto.newSalt()
        let keychain = UncheckedBox(keychain)
        let tag = try await Self.offMain {
            try keychain.value.pinCheckTag(try PinLockCrypto.stretch(pin: pin, salt: salt))
        }
        return Data([Self.checkVersion]) + salt + tag
    }

    /// salt ‖ PBKDF2(PIN), from before checks were tied to the enclave. Still
    /// accepted; the "ask" PIN's is replaced on its next correct entry, the
    /// distress PIN's when it's set again.
    static func isOlderCheck(_ check: Data) -> Bool { check.count == PinLockCrypto.saltSize + 32 }

    private func matches(_ pin: String, check: Data?) async -> Bool {
        guard let check else { return false }
        if Self.isOlderCheck(check) {
            let salt = Data(check.prefix(PinLockCrypto.saltSize))
            guard let digest = try? await Self.offMain({ try PinLockCrypto.stretch(pin: pin, salt: salt) }) else { return false }
            return PinLockCrypto.equal(digest, Data(check.suffix(32)))
        }
        guard check.count == 1 + PinLockCrypto.saltSize + 32, check.first == Self.checkVersion else { return false }
        let salt = Data(check.dropFirst().prefix(PinLockCrypto.saltSize))
        let keychain = UncheckedBox(keychain)
        guard let tag = try? await Self.offMain({
            try keychain.value.pinCheckTag(try PinLockCrypto.stretch(pin: pin, salt: salt))
        }) else { return false }
        return PinLockCrypto.equal(tag, Data(check.suffix(32)))
    }

    /// Whether the distress PIN's check predates the enclave (set it again).
    public var distressPinNeedsRenewal: Bool {
        guard let check = try? keychain.loadSecret(for: Item.distressCheck) else { return false }
        return Self.isOlderCheck(check)
    }

    /// PBKDF2's 600k rounds take a few tenths of a second: not on the main thread.
    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try work() }.value
    }

    private func currentLockout() -> Date? {
        guard let raw = try? keychain.loadSecret(for: Item.lockedUntil),
              let seconds = Double(String(decoding: raw, as: UTF8.self)) else { return nil }
        let until = Date(timeIntervalSince1970: seconds)
        return until > now() ? until : nil
    }

    private func recordFailure() -> Date? {
        let raw = try? keychain.loadSecret(for: Item.failures)
        let failures = (raw.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0) + 1
        try? keychain.storeSecret(Data(String(failures).utf8), for: Item.failures)
        guard failures > Self.freeAttempts else { return nil }
        let lockout = min(Self.baseLockout * pow(2, Double(failures - Self.freeAttempts - 1)), Self.maxLockout)
        let until = now().addingTimeInterval(lockout)
        try? keychain.storeSecret(Data(String(until.timeIntervalSince1970).utf8), for: Item.lockedUntil)
        return until
    }

    private func resetFailures() {
        try? keychain.deleteSecret(for: Item.failures)
        try? keychain.deleteSecret(for: Item.lockedUntil)
    }
}

/// Hands the Keychain to the PBKDF2 work off the main thread, as the app did
/// (KeychainSecureStore is thread-safe; the Keychain API is).
private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
