//
//  AppLockShield.swift
//  Relay
//
//  The one shield over Relay, drawn from AppLock's state: the app-switcher
//  blur and the Face ID lock screen in one window, the PIN screen in another
//  above it (so it covers the Face ID screen, and a sheet or full-screen photo
//  can't sit above either: they're above everything in the app's own window).
//

import AppLock
import LocalAuthentication
import SwiftUI
import UIKit

@MainActor
final class AppLockShield: AppLockPresenter {
    private let privacy = PrivacyLayer()
    private let pin = PinLayer()
    private weak var model: AppModel?
    /// The app-switcher blur is up ("Everything" mode, while away).
    private var obscured = false
    private var drawn: (privacy: PrivacyInputs?, pinLocked: Bool?) = (nil, nil)

    private struct PrivacyInputs: Equatable {
        var obscured: Bool
        var locked: Bool
        var authenticating: Bool
    }

    init(model: AppModel) {
        self.model = model
    }

    func present(_ state: AppLock.State, force: Bool) {
        guard let model else { return }
        let inputs = PrivacyInputs(obscured: obscured, locked: state.screenLocked, authenticating: state.authenticating)
        if force || drawn.privacy != inputs {
            drawn.privacy = inputs
            let appLock = model.appLock
            privacy.update(obscured: inputs.obscured, locked: inputs.locked, authenticating: inputs.authenticating) {
                Task { await appLock.unlock(.biometrics) }
            }
        }
        if force || drawn.pinLocked != state.pinLocked {
            drawn.pinLocked = state.pinLocked
            pin.update(locked: state.pinLocked, model: model)
        }
    }

    func obscure() {
        switch AppSwitcherPrivacy.mode {
        case .everything:
            obscured = true
            // Synchronously: the app-switcher snapshot is taken right after this.
            redraw()
        case .content:
            AppSwitcherPrivacy.shared.hide()
        case .off:
            break
        }
    }

    func unobscure() {
        obscured = false
        AppSwitcherPrivacy.shared.show()
        redraw()
    }

    private func redraw() {
        guard let model else { return }
        present(model.appLock.state, force: false)
    }
}

/// A window above the app's own (sheets and full-screen covers included) that
/// shows the app-switcher blur or the lock screen.
@MainActor
private final class PrivacyLayer {

    @Observable
    final class State {
        var obscured = false
        var locked = false
        var authenticating = false
        var onUnlock: () -> Void = {}
    }

    private let state = State()
    private var window: UIWindow?
    private weak var shieldLogo: UIImageView?

    func update(obscured: Bool, locked: Bool, authenticating: Bool, onUnlock: @escaping () -> Void) {
        state.obscured = obscured
        state.locked = locked
        state.authenticating = authenticating
        state.onUnlock = onUnlock
        guard obscured || locked else {
            window?.isHidden = true
            return
        }
        if locked {
            // Don't leave a half-typed message showing in the keyboard.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        if window == nil {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let scene = scenes.first(where: { $0.activationState == .foregroundActive })
                ?? scenes.first(where: { $0.activationState == .foregroundInactive })
                ?? scenes.first
            else { return }
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 1
            let host = UIHostingController(rootView: ShieldView(state: state))
            host.view.backgroundColor = .clear
            host.view.accessibilityViewIsModal = true
            window.rootViewController = host
            self.window = window
        }
        // A heavy blur put in place through UIKit, so it's there in the very
        // next frame: the app-switcher snapshot can be taken before SwiftUI
        // renders. Strong enough that photos and text aren't readable.
        if let root = window?.rootViewController?.view, !(root.subviews.first is UIVisualEffectView) {
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
            blur.frame = root.bounds
            blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            let dim = UIView(frame: blur.bounds)
            dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            dim.backgroundColor = UIColor.black.withAlphaComponent(0.35)
            blur.contentView.addSubview(dim)
            // The logo is added here too (not only in SwiftUI) so it's in
            // the snapshot.
            let logo = UIImageView(image: UIImage(named: "RelayLogo"))
            logo.contentMode = .scaleAspectFit
            logo.translatesAutoresizingMaskIntoConstraints = false
            blur.contentView.addSubview(logo)
            NSLayoutConstraint.activate([
                logo.centerXAnchor.constraint(equalTo: blur.contentView.centerXAnchor),
                logo.centerYAnchor.constraint(equalTo: blur.contentView.centerYAnchor),
                logo.widthAnchor.constraint(equalToConstant: 170),
            ])
            shieldLogo = logo
            root.insertSubview(blur, at: 0)
        }
        // The lock screen draws its own logo, with the unlock button.
        shieldLogo?.isHidden = locked
        window?.isHidden = false
    }

    private struct ShieldView: View {
        let state: State

        var body: some View {
            ZStack {
                if state.locked {
                    ScreenLockView(isAuthenticating: state.authenticating, onUnlock: state.onUnlock)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .environment(\.colorScheme, .dark)
        }
    }
}

/// The PIN screen's window, above the privacy layer.
@MainActor
private final class PinLayer {
    private var window: UIWindow?

    func update(locked: Bool, model: AppModel) {
        guard locked else {
            window?.isHidden = true
            window = nil
            return
        }
        // Don't leave a half-typed message showing in the keyboard.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        guard window == nil else { window?.isHidden = false; return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        else { return }
        let window = UIWindow(windowScene: scene)
        // Above the app-switcher blur and the Face ID lock.
        window.windowLevel = .alert + 2
        let host = UIHostingController(rootView: PinLockView().environment(model))
        host.view.backgroundColor = .systemBackground
        host.view.accessibilityViewIsModal = true
        window.rootViewController = host
        window.isHidden = false
        self.window = window
    }
}

private struct ScreenLockView: View {
    let isAuthenticating: Bool
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            // The shield window's blur sits behind this.
            VStack(spacing: 28) {
                Image("RelayLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 170)
                    .accessibilityLabel("Relay")

                Label("Locked", systemImage: "lock.fill")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.75))

                Button(action: onUnlock) {
                    HStack(spacing: 8) {
                        if isAuthenticating {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(0.85)
                        } else {
                            Image(systemName: biometricIcon)
                        }
                        Text(isAuthenticating ? "Authenticating…" : "Unlock")
                    }
                    .font(.headline)
                    .frame(width: 200, height: 50)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .foregroundStyle(.white)
                }
                .disabled(isAuthenticating)
            }
        }
    }

    private var biometricIcon: String {
        let context = LAContext()
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            return context.biometryType == .faceID ? "faceid" : "touchid"
        }
        return "lock.open.fill"
    }
}
