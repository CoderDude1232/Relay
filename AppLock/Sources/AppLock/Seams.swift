//
//  Seams.swift
//  AppLock
//
//  What App Lock needs from the rest of Relay. The app passes the real ones
//  (KeychainSecureStore, AppModel, RelayAPIClient, BiometricGate, the shield
//  windows, PanicModeManager); the tests pass fakes.
//

import CryptoKit
import Foundation
import SecureStorage

/// The Keychain items the lock reads and writes. KeychainSecureStore is the
/// real one (below); the Secure Enclave and OPRF code stays in SecureStorage.
public protocol AppLockKeychain: AnyObject {
    func loadSecret(for account: String) throws -> Data?
    func storeSecret(_ value: Data, for account: String) throws
    func deleteSecret(for account: String) throws

    /// The enclave-bound PIN check tag for a stretched PIN (PinCheck.swift).
    func pinCheckTag(_ stretched: Data) throws -> Data

    // Forget mode's sealed database key (PinLock.swift).
    func pinLockDeviceSecret() throws -> Data
    func databaseKeyBytes() throws -> Data
    func storeSealedDatabaseKey(_ sealed: Data, salt: Data) throws
    func sealedDatabaseKey() throws -> (salt: Data, sealed: Data)?
    func hasSealedDatabaseKey() throws -> Bool
    func isDatabaseKeyForgotten() throws -> Bool
    func forgetDatabaseKey() throws
    /// Puts the master key back from the sealed copy; throws
    /// PinLockError.sealedKeyDidNotOpen for the wrong KEK.
    func restoreSealedDatabaseKey(kek: SymmetricKey) throws
    func removePinLock() throws
}

extension KeychainSecureStore: AppLockKeychain {
    public func databaseKeyBytes() throws -> Data { try databaseKey().bytes }
    public func restoreSealedDatabaseKey(kek: SymmetricKey) throws {
        try restoreDatabaseKey(kek: kek)
    }
}

/// The relay's answer to one PIN attempt (RelayKit's PinGuardResult).
public enum PinGuardAnswer: Sendable, Equatable {
    case evaluated(Data, attemptsLeft: Int)
    /// No key: never set up, turned off, or replaced.
    case noKey
    /// Too many wrong PINs: the relay has just deleted the key for good.
    case exhausted
}

/// The relay's PIN guard for this device, and the emergency wipe.
public protocol PinGuardRelay: Sendable {
    func enrol(blinded: Data) async throws -> Data
    func setVerifier(_ verifier: Data) async throws
    func evaluate(blinded: Data) async throws -> PinGuardAnswer
    func confirm(verifier: Data) async throws
    func deleteKey() async throws
    /// The identity-signed wipe to every device on the account.
    func sendEmergencyWipe() async throws
}

/// The database and the service on it (AppModel).
@MainActor
public protocol AppLockDatabase: AnyObject {
    /// Open, with the service running.
    var isOpen: Bool { get }
    /// Closed behind the PIN screen.
    var isClosedForLock: Bool { get }
    /// Stops the service and closes the database (the key is left alone).
    func closeForLock()
    /// Message text kept outside the database: previews, Watch, share sheet,
    /// widgets, Spotlight, delivered notifications, temporary media.
    func clearPlaintextCopies()
    /// The right PIN: open the database as at launch.
    func reopenAfterUnlock() async
    /// Erase this device and land on the sign-up screen.
    func wipe()
    /// The relay while the database is closed (the saved account), if any.
    func lockedRelay() -> PinGuardRelay?
    /// The running service's relay, only while the database is open.
    func openRelay() -> PinGuardRelay?
}

/// Face ID (or the passcode).
@MainActor
public protocol DeviceOwnerAuthenticator {
    func authenticate(reason: String) async -> Bool
}

/// Panic Mode's hidden chats.
@MainActor
public protocol HiddenChats: AnyObject {
    /// Hides them again.
    func lockHiddenChats()
}

/// The shield windows. Told every time the lock state may have changed, and
/// when Relay is about to leave or come back to the screen.
@MainActor
public protocol AppLockPresenter: AnyObject {
    /// `force`: draw even if nothing changed (a window scene just appeared).
    func present(_ state: AppLock.State, force: Bool)
    /// Relay is leaving the screen: hide what the app-switcher snapshot shouldn't show.
    func obscure()
    /// Back on screen.
    func unobscure()
}
