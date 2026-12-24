//
//  Fakes.swift
//  AppLockTests
//
//  Stand-ins for the Keychain, the database, the relay, Face ID, Panic Mode
//  and the shield. The relay's OPRF is the real maths with a local scalar, as
//  in SecureStorage's PinLockTests.
//

import Clibsodium
import CryptoKit
import Foundation
import SecureStorage

@testable import AppLock

final class FakeKeychain: AppLockKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: Data] = [:]
    private var masterKey: Data? = Data(repeating: 7, count: 32)
    private var sealed: (salt: Data, sealed: Data)?
    /// Stands in for the enclave key: the tag is an HMAC under it.
    private let enclaveKey = SymmetricKey(size: .bits256)
    private let deviceSecret = Data(repeating: 9, count: 32)

    var hasMasterKey: Bool { lock.withLock { masterKey != nil } }
    func secret(_ name: String) -> Data? { lock.withLock { secrets[name] } }

    func loadSecret(for account: String) throws -> Data? { lock.withLock { secrets[account] } }
    func storeSecret(_ value: Data, for account: String) throws { lock.withLock { secrets[account] = value } }
    func deleteSecret(for account: String) throws { _ = lock.withLock { secrets.removeValue(forKey: account) } }

    func pinCheckTag(_ stretched: Data) throws -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: stretched, using: enclaveKey))
    }

    func pinLockDeviceSecret() throws -> Data { deviceSecret }
    func databaseKeyBytes() throws -> Data {
        try lock.withLock {
            guard let masterKey else { throw PinLockError.keyForgotten }
            return masterKey
        }
    }
    func storeSealedDatabaseKey(_ sealed: Data, salt: Data) throws { lock.withLock { self.sealed = (salt, sealed) } }
    func sealedDatabaseKey() throws -> (salt: Data, sealed: Data)? { lock.withLock { sealed } }
    func hasSealedDatabaseKey() throws -> Bool { lock.withLock { sealed != nil } }
    func isDatabaseKeyForgotten() throws -> Bool { lock.withLock { sealed != nil && masterKey == nil } }
    func forgetDatabaseKey() throws {
        try lock.withLock {
            guard sealed != nil else { throw PinLockError.notSealed }
            masterKey = nil
        }
    }
    func restoreSealedDatabaseKey(kek: SymmetricKey) throws {
        guard let sealed = lock.withLock({ sealed }) else { throw PinLockError.notSealed }
        let bytes = try PinLockCrypto.open(sealed.sealed, with: kek)
        lock.withLock { masterKey = bytes }
    }
    func removePinLock() throws {
        try lock.withLock {
            if sealed != nil && masterKey == nil { throw PinLockError.keyForgotten }
            sealed = nil
        }
    }
}

/// The relay's PIN guard: a per-device scalar, counting wrong PINs to 10.
final class FakeRelay: PinGuardRelay, @unchecked Sendable {
    enum Call: Equatable { case enrol, setVerifier, evaluate, confirm, deleteKey, emergencyWipe }
    private let lock = NSLock()
    private var key: Data?
    private var verifier: Data?
    private var attemptsLeft = 10
    private(set) var calls: [Call] { get { lock.withLock { _calls } } set { lock.withLock { _calls = newValue } } }
    private var _calls: [Call] = []
    var offline = false

    private func record(_ call: Call) { lock.withLock { _calls.append(call) } }

    func enrol(blinded: Data) async throws -> Data {
        record(.enrol)
        if offline { throw URLError(.notConnectedToInternet) }
        var k = [UInt8](repeating: 0, count: 32)
        crypto_core_ristretto255_scalar_random(&k)
        lock.withLock { key = Data(k); attemptsLeft = 10 }
        return Self.evaluate(Data(k), blinded)
    }
    func setVerifier(_ verifier: Data) async throws {
        record(.setVerifier)
        lock.withLock { self.verifier = verifier }
    }
    func evaluate(blinded: Data) async throws -> PinGuardAnswer {
        record(.evaluate)
        if offline { throw URLError(.notConnectedToInternet) }
        return lock.withLock {
            guard let key else { return .noKey }
            attemptsLeft -= 1
            if attemptsLeft < 0 { self.key = nil; return .exhausted }
            return .evaluated(Self.evaluate(key, blinded), attemptsLeft: attemptsLeft)
        }
    }
    func confirm(verifier: Data) async throws {
        record(.confirm)
        lock.withLock { if verifier == self.verifier { attemptsLeft = 10 } }
    }
    func deleteKey() async throws {
        record(.deleteKey)
        lock.withLock { key = nil }
    }
    func sendEmergencyWipe() async throws { record(.emergencyWipe) }

    private static func evaluate(_ scalar: Data, _ blinded: Data) -> Data {
        var out = [UInt8](repeating: 0, count: 32)
        precondition(crypto_scalarmult_ristretto255(&out, [UInt8](scalar), [UInt8](blinded)) == 0)
        return Data(out)
    }
}

@MainActor
final class FakeDatabase: AppLockDatabase {
    enum Event: Equatable { case close, clearCopies, reopen, wipe }
    var events: [Event] = []
    var isOpen = true
    var isClosedForLock = false
    /// Whether the master key was still there when the database closed.
    var keyPresentAtClose: [Bool] = []
    let relay: FakeRelay
    let keychain: FakeKeychain

    init(relay: FakeRelay, keychain: FakeKeychain) {
        self.relay = relay
        self.keychain = keychain
    }

    func closeForLock() {
        events.append(.close)
        keyPresentAtClose.append(keychain.hasMasterKey)
        isOpen = false
        isClosedForLock = true
    }
    func clearPlaintextCopies() { events.append(.clearCopies) }
    func reopenAfterUnlock() async {
        events.append(.reopen)
        isClosedForLock = false
        isOpen = true
    }
    func wipe() {
        events.append(.wipe)
        isOpen = false
        isClosedForLock = false
    }
    func lockedRelay() -> (any PinGuardRelay)? { relay }
    func openRelay() -> (any PinGuardRelay)? { isOpen ? relay : nil }
}

@MainActor
final class FakeAuthenticator: DeviceOwnerAuthenticator {
    var succeeds = true
    var asked = 0
    func authenticate(reason: String) async -> Bool {
        asked += 1
        return succeeds
    }
}

@MainActor
final class FakeHiddenChats: HiddenChats {
    var locked = 0
    func lockHiddenChats() { locked += 1 }
}

@MainActor
final class FakePresenter: AppLockPresenter {
    var states: [AppLock.State] = []
    var obscured = false
    func present(_ state: AppLock.State, force: Bool) { states.append(state) }
    func obscure() { obscured = true }
    func unobscure() { obscured = false }
}

/// A clock the tests move by hand.
@MainActor
final class FakeClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// One App Lock wired to fakes, with its own UserDefaults.
@MainActor
struct Harness {
    let keychain = FakeKeychain()
    let relay = FakeRelay()
    let database: FakeDatabase
    let authenticator = FakeAuthenticator()
    let hiddenChats = FakeHiddenChats()
    let presenter = FakePresenter()
    let clock = FakeClock()
    let defaults: UserDefaults
    let panicControl: PanicControl

    final class PanicControl { var requestedAt: TimeInterval = 0 }

    init(defaults setup: (UserDefaults) -> Void = { _ in }) {
        database = FakeDatabase(relay: relay, keychain: keychain)
        defaults = UserDefaults(suiteName: "AppLockTests-\(UUID().uuidString)")!
        setup(defaults)
        panicControl = PanicControl()
    }

    /// A fresh App Lock over the same Keychain and settings: a new launch.
    func launch() -> AppLock {
        let clock = self.clock
        let panic = panicControl
        let lock = AppLock(keychain: keychain, defaults: defaults, authenticator: authenticator,
                           panicControlRequestedAt: { panic.requestedAt }, now: { clock.now },
                           screenPromptDelay: .zero, distressRelayTimeout: .seconds(6))
        lock.database = database
        lock.presenter = presenter
        lock.hiddenChats = hiddenChats
        return lock
    }
}
