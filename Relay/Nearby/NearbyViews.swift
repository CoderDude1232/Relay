//
//  NearbyViews.swift
//  Relay
//
//  What Bluetooth messaging looks like: the label at the top of a chat, the
//  sheet behind it, and the explanation shown before iOS asks for permission.
//

import RelayKit
import SwiftUI
import UIKit

extension NearbyStatus {
    var label: String {
        switch self {
        case .usingBluetooth: "Using Bluetooth"
        case .throughNearbyPhone: "Using a nearby phone's connection"
        case .waiting: "No connection. Texts will send later"
        case .needsBluetooth: "Turn on Bluetooth to text people nearby"
        case .needsConnection: "Connect once to text over Bluetooth"
        }
    }

    var symbol: String {
        switch self {
        case .usingBluetooth: "dot.radiowaves.left.and.right"
        case .throughNearbyPhone: "iphone.radiowaves.left.and.right"
        case .waiting: "wifi.slash"
        case .needsBluetooth, .needsConnection: "exclamationmark.circle"
        }
    }

    var isWorking: Bool { self == .usingBluetooth || self == .throughNearbyPhone }

    func explanation(name: String?) -> String {
        let them = name ?? "the other person"
        switch self {
        case .usingBluetooth:
            return "Your phone and \(them)'s are connected directly over Bluetooth. Texts, replies and reactions go straight across, end-to-end encrypted as always. Keep Relay open on both phones. Photos, voice messages and calls need a connection."
        case .throughNearbyPhone:
            return "You have no signal, so another Relay user's phone nearby is passing your messages on. That phone can't read them, and can't see who you are or who you're messaging. Texts work best; photos and calls wait until you have a connection."
        case .waiting:
            return "Your texts are saved and send by themselves when you're back online, or when a phone running Relay is close enough to help. Photos and calls need a connection."
        case .needsBluetooth:
            return "With Bluetooth on, Relay can text people you chat with when they're nearby, or send through a nearby Relay user's phone, even with no signal."
        case .needsConnection:
            return "This phone hasn't reached Relay in over a week, so it can't prove who you are to other phones. Connect to the internet once and Bluetooth works again."
        }
    }
}

/// The label under a chat's title bar. Tapping it explains.
struct NearbyStatusPill: View {
    let status: NearbyStatus
    var name: String?
    let nearby: NearbyService
    @State private var showingInfo = false

    var body: some View {
        Button { showingInfo = true } label: {
            Label(status.label, systemImage: status.symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(status.isWorking ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassCompat(in: .capsule)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .accessibilityHint("Explains how your messages are being sent")
        .sheet(isPresented: $showingInfo) { NearbyInfoSheet(status: status, name: name, nearby: nearby) }
        .onChange(of: status) { _, new in
            AccessibilityNotification.Announcement(new.label).post()
        }
    }
}

private struct NearbyInfoSheet: View {
    let status: NearbyStatus
    let name: String?
    let nearby: NearbyService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NearbyExplanation(symbol: status.symbol, title: status.label, detail: status.explanation(name: name)) {
            if status == .needsBluetooth {
                switch nearby.availability {
                case .denied:
                    NearbySheetButton(title: "Open Settings") {
                        dismiss()
                        NearbyService.openAppSettings()
                    }
                case .off:
                    Text("Bluetooth is off. Turn it on in Control Center or Settings.")
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                default:
                    NearbySheetButton(title: "Continue") {
                        dismiss()
                        nearby.askForBluetooth()
                    }
                }
            }
            Button("Done") { dismiss() }.padding(.bottom, 8)
        }
    }
}

/// Shown once before iOS asks, for a new account. After an update, What's New
/// does this job.
struct NearbyPrimerSheet: View {
    static let seenKey = "relay.nearbyPrimerSeen"
    let onContinue: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NearbyExplanation(
            symbol: "dot.radiowaves.left.and.right", title: "Text Without Signal",
            detail: "Relay can use Bluetooth to text people you chat with when one of you has no signal, and to pass encrypted messages on for Relay users nearby. No other phone can read them. It only works while Relay is open, and you can turn it off in Privacy settings."
        ) {
            // One button, as iOS asks the real question next.
            NearbySheetButton(title: "Continue") {
                dismiss()
                onContinue()
            }
        }
        .interactiveDismissDisabled()
        .onAppear { UserDefaults.standard.set(true, forKey: Self.seenKey) }
    }
}

/// Gets to iOS's Bluetooth question by way of an explanation: What's New after
/// an update, or `NearbyPrimerSheet` once a new account's other sheets are done.
struct NearbyPrimerPresenter: ViewModifier {
    let service: MessagingService
    let appLocked: Bool
    @Environment(AppModel.self) private var model

    private var isShown: Bool {
        model.showNearbyPrimer && !appLocked && !model.showWhatsNew && !model.showNotificationPrimer
            && !model.showPhoneOnboarding && !model.showSetup
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { isShown }, set: { if !$0 { model.showNearbyPrimer = false } })) {
                NearbyPrimerSheet { service.nearby.askForBluetooth() }
            }
            .onChange(of: model.showWhatsNew) { _, shown in
                // It has just explained Bluetooth.
                if !shown { service.nearby.askForBluetooth() }
            }
            .onChange(of: model.showNotificationPrimer) { _, shown in
                if !shown, NearbyService.needsPrimer { model.showNearbyPrimer = true }
            }
    }
}

private struct NearbyExplanation<Actions: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder let actions: Actions

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: symbol)
                    .font(.system(size: 48))
                    .foregroundStyle(Color.accentColor)
                    .symbolRenderingMode(.hierarchical)
                    .accessibilityHidden(true)
                    .padding(.top, 36)
                Text(title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text(detail)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 28)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 14) { actions }
                .padding(.horizontal, 28)
                .padding(.vertical, 16)
        }
        .presentationDetents([.medium, .large])
    }
}

private struct NearbySheetButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
    }
}

/// The Bluetooth section of Privacy settings.
struct NearbySettingsSection: View {
    let nearby: NearbyService
    @AppStorage(NearbyPreferences.enabledKey) private var isOn = true
    @AppStorage(NearbyPreferences.helpOthersKey) private var helpsOthers = true

    var body: some View {
        Section {
            SettingsToggleRow(systemName: "dot.radiowaves.left.and.right", color: .blue, title: "Bluetooth Messaging",
                              info: "When you or someone you chat with has no signal and you're close by, texts go straight between your phones, end-to-end encrypted. Relay looks for phones only while it's open, and never shows who is nearby.",
                              isOn: $isOn)
            if isOn {
                SettingsToggleRow(systemName: "iphone.radiowaves.left.and.right", color: .green, title: "Help Nearby Phones",
                                  info: "While Relay is open, your phone can pass on encrypted messages for Relay users nearby who have no signal, and theirs can do the same for you. Your phone can't read them or tell who they're from. It uses at most 10 MB of your data a day, and pauses in Low Data Mode and Low Power Mode. Relay's server sees your IP address with the messages you pass on.",
                                  isOn: $helpsOthers)
                permissionRow
            }
        } header: {
            Text("No Signal")
        } footer: {
            Text("Texts people nearby over Bluetooth when there's no connection. Only while Relay is open.")
        }
        .onChange(of: isOn) { _, on in
            nearby.settingsChanged()
            if on { nearby.askForBluetooth() }
        }
        .onChange(of: helpsOthers) { nearby.settingsChanged() }
    }

    @ViewBuilder
    private var permissionRow: some View {
        if nearby.availability == .denied {
            Button("Allow Bluetooth in Settings") { NearbyService.openAppSettings() }
        } else if !BluetoothRadio.hasBeenAsked {
            Button("Allow Bluetooth") { nearby.askForBluetooth() }
        }
    }
}

extension NearbyService {
    static func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    /// The explanation for a new account hasn't been shown, and iOS hasn't asked.
    static var needsPrimer: Bool {
        !BluetoothRadio.hasBeenAsked && NearbyPreferences.isEnabled && !UserDefaults.standard.bool(forKey: NearbyPrimerSheet.seenKey)
    }
}
