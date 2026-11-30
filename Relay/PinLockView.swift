//
//  PinLockView.swift
//  Relay
//
//  The Relay PIN screen (PinLockManager), in its own window above the app and
//  its sheets, like the Face ID lock (PrivacyShield). The distress PIN is
//  typed here too and looks the same as unlocking.
//

import SwiftUI
import UIKit

@MainActor
final class PinLockShield {
    static let shared = PinLockShield()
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

struct PinLockView: View {
    @Environment(AppModel.self) private var model
    @State private var pin = ""
    @State private var message: String?
    @State private var working = false
    @State private var shake = 0
    @State private var waitUntil: Date?
    /// The user's theme (wallpaper or gradient), behind the glass keys.
    @State private var appearance = ChatAppearance()

    private static let maxDigits = 8
    private static let minDigits = 4

    var body: some View {
        ZStack {
            // The same softened theme as the chat list, so the glass keys
            // have colour to pick up; plain when there's no wallpaper.
            appearance.pageBackground.ignoresSafeArea()
            // The theme's colour, or purple when none was picked (the
            // default accent is pink).
            PinGlow(tint: appearance.bubbleTintHex == nil ? PinGlow.defaultTint : appearance.bubbleTint)
            VStack(spacing: 0) {
                Spacer(minLength: 20)
                Image(systemName: "lock.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Enter your PIN")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.top, 16)
                dots
                    .padding(.top, 22)
                    .modifier(Shake(animatableData: CGFloat(shake)))
                Group {
                    if working {
                        ProgressView()
                    } else if let message {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    } else {
                        Text(" ").font(.footnote)
                    }
                }
                .frame(minHeight: 40)
                .padding(.horizontal, 32)
                .padding(.top, 14)
                Spacer(minLength: 20)
                keypad
                    .padding(.bottom, 36)
            }
            .frame(maxWidth: 420)
        }
        .disabled(working)
    }

    private var dots: some View {
        HStack(spacing: 16) {
            ForEach(0..<max(Self.minDigits, pin.count), id: \.self) { i in
                Circle()
                    .fill(i < pin.count ? Color.primary : Color.clear)
                    .overlay { Circle().strokeBorder(Color.primary.opacity(i < pin.count ? 1 : 0.35), lineWidth: 1.5) }
                    .frame(width: 13, height: 13)
            }
        }
        .animation(.spring(duration: 0.2), value: pin.count)
        .accessibilityElement()
        .accessibilityLabel("\(pin.count) digits entered")
    }

    private var keypad: some View {
        GlassContainer {
        VStack(spacing: 18) {
            ForEach([["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]], id: \.self) { row in
                HStack(spacing: 26) { ForEach(row, id: \.self) { digitKey($0) } }
            }
            HStack(spacing: 26) {
                Button { pin.removeLast() } label: {
                    Image(systemName: "delete.left")
                        .font(.title2)
                        .foregroundStyle(.primary)
                        .frame(width: 76, height: 76)
                }
                .disabled(pin.isEmpty)
                .opacity(pin.isEmpty ? 0.3 : 1)
                .accessibilityLabel("Delete")
                digitKey("0")
                Button { submit() } label: {
                    Image(systemName: "arrow.right")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(canSubmit ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                        .frame(width: 76, height: 76)
                        .pinKeyGlass()
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .accessibilityLabel("Unlock")
            }
        }
        }
    }

    private var canSubmit: Bool { pin.count >= Self.minDigits && !working }

    private func digitKey(_ digit: String) -> some View {
        Button {
            guard pin.count < Self.maxDigits else { return }
            pin.append(digit)
            if message != nil, waitUntil == nil { message = nil }
        } label: {
            Text(digit)
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 76, height: 76)
                .pinKeyGlass()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(digit)
    }

    private func submit() {
        if let waitUntil, waitUntil > Date() {
            message = Self.waitText(waitUntil)
            return
        }
        let entered = pin
        working = true
        message = nil
        Task {
            let result = await PinLockManager.shared.unlock(pin: entered, model: model)
            working = false
            pin = ""
            switch result {
            case .unlocked:
                break
            case .wrong(let left):
                withAnimation(.default) { shake += 1 }
                if let left {
                    message = left == 0 ? "Wrong PIN. One more wrong PIN erases Relay's messages on this iPhone."
                        : "Wrong PIN. \(left) \(left == 1 ? "try" : "tries") left."
                } else {
                    message = "Wrong PIN."
                }
            case .waitUntil(let date):
                withAnimation(.default) { shake += 1 }
                waitUntil = date
                message = Self.waitText(date)
            case .needsInternet:
                message = "Connect to the internet to unlock Relay."
            case .erased:
                message = nil
            case .failed(let text):
                message = text
            }
        }
    }

    private static func waitText(_ date: Date) -> String {
        let seconds = Int(date.timeIntervalSinceNow.rounded(.up))
        return seconds >= 60 ? "Too many tries. Try again in \(seconds / 60 + 1) minutes."
            : "Too many tries. Try again in \(max(seconds, 1)) seconds."
    }
}

private extension View {
    /// A round Liquid Glass key that reacts to touch (material on older iOS).
    @ViewBuilder
    func pinKeyGlass() -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(), in: .circle)
        } else {
            background(.ultraThinMaterial, in: .circle)
        }
    }
}

/// Two faint, slowly drifting patches of the theme's colour behind the keys:
/// enough for the glass to catch, far quieter than the onboarding gradient.
/// Still with Reduce Motion.
private struct PinGlow: View {
    static let defaultTint = Color(red: 0.55, green: 0.36, blue: 1.0)
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                let size = geo.size
                let strength = colorScheme == .dark ? 0.34 : 0.22
                ZStack {
                    blob(tint.opacity(strength),
                         at: CGPoint(x: 0.28 + 0.10 * sin(t / 7), y: 0.30 + 0.07 * cos(t / 9)),
                         radius: 0.95, in: size)
                    blob(tint.opacity(strength * 0.8),
                         at: CGPoint(x: 0.74 + 0.09 * cos(t / 8), y: 0.66 + 0.08 * sin(t / 6)),
                         radius: 1.05, in: size)
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func blob(_ color: Color, at point: CGPoint, radius: CGFloat, in size: CGSize) -> some View {
        let diameter = radius * size.width
        return Circle()
            .fill(RadialGradient(colors: [color, color.opacity(0)], center: .center,
                                 startRadius: 0, endRadius: diameter / 2))
            .frame(width: diameter, height: diameter)
            .position(x: point.x * size.width, y: point.y * size.height)
    }
}

/// A short side-to-side shake for a wrong PIN.
private struct Shake: GeometryEffect {
    var animatableData: CGFloat
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 10 * sin(animatableData * .pi * 4), y: 0))
    }
}
