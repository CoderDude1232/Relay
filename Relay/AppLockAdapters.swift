//
//  AppLockAdapters.swift
//  Relay
//
//  The app's side of AppLock's seams: the relay's PIN guard and emergency
//  wipe (RelayAPIClient), Face ID (BiometricGate), Panic Mode's hidden chats
//  and the control's Darwin notification. AppModel is the database seam
//  (AppModel.swift); AppLockShield is the presenter.
//

import AppLock
import Foundation
import RelayKit
import SecureStorage

/// The relay's PIN guard for this device.
struct RelayPinGuard: PinGuardRelay, @unchecked Sendable {
    let api: RelayAPIClient
    let keychain: KeychainSecureStore
    let credentials: RelayCredentials

    func enrol(blinded: Data) async throws -> Data { try await api.enrolPinGuard(blinded: blinded) }
    func setVerifier(_ verifier: Data) async throws { try await api.setPinGuardVerifier(verifier) }
    func evaluate(blinded: Data) async throws -> PinGuardAnswer {
        switch try await api.evaluatePinGuard(blinded: blinded) {
        case .evaluated(let evaluated, let attemptsLeft): .evaluated(evaluated, attemptsLeft: attemptsLeft)
        case .noKey: .noKey
        case .exhausted: .exhausted
        }
    }
    func confirm(verifier: Data) async throws { _ = try await api.confirmPinGuard(verifier: verifier) }
    func deleteKey() async throws { try await api.deletePinGuard() }
    func sendEmergencyWipe() async throws {
        try await MessagingService.sendNukeCommand(api: api, keychain: keychain, credentials: credentials)
    }
}

struct BiometricAuthenticator: DeviceOwnerAuthenticator {
    func authenticate(reason: String) async -> Bool {
        await BiometricGate.authenticate(reason: reason)
    }
}

extension PanicModeManager: HiddenChats {
    func lockHiddenChats() { deactivate() }
}

/// Forwards the Panic Mode control's Darwin notification to AppLock, so chats
/// hide straight away when it fires while Relay is running.
@MainActor
final class PanicControlObserver {
    private weak var appLock: AppLock?

    init(appLock: AppLock) {
        self.appLock = appLock
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let control = Unmanaged<PanicControlObserver>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in control.appLock?.panicControlFired() }
            },
            PanicModeManager.controlLockNotification as CFString, nil, .deliverImmediately
        )
    }
}
