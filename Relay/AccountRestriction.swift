//
//  AccountRestriction.swift
//  Relay
//

import DeviceCheck
import Foundation
import RelayKit
import Security
import SwiftUI

/// Why the relay has stopped serving this account or iPhone (server README
/// "Suspended accounts" and "Bans").
enum AccountRestriction: Equatable {
    /// An admin suspended the account. It can still delete itself.
    case suspended
    /// This iPhone is banned (Apple DeviceCheck): no account works on it.
    case deviceBanned

    init?(reason: String) {
        switch reason {
        case RelayDeviceCheck.accountSuspended: self = .suspended
        case RelayDeviceCheck.deviceNotAllowed: self = .deviceBanned
        default: return nil
        }
    }
}

/// "iPhone" or "iPad", for the blocked screen's wording.
enum DeviceName {
    static var current: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
}

/// Which rule the relay says was broken, kept in this device's Keychain
/// next to DeviceAppeal so it outlives sign-out and the account.
nonisolated enum RestrictionRule {
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "app.relaymsg.restriction-rule",
        kSecAttrAccount: "rule",
    ]

    static func load() -> String? {
        var q = query
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ rule: String?) {
        SecItemDelete(query as CFDictionary)
        guard let rule, let data = rule.data(using: .utf8) else { return }
        var q = query
        q[kSecValueData] = data
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func title(_ rule: String) -> String {
        switch ReportReason(rawValue: rule) {
        case .spam: "Spam"
        case .harassment: "Harassment or bullying"
        case .inappropriate: "Inappropriate content"
        case .impersonation: "Pretending to be someone else"
        case .childSafety: "Child safety"
        case .violence: "Threats of violence"
        case .terrorism: "Terrorism or violent extremism"
        case .other, nil: "Breaking Relay's rules"
        }
    }

    static func explanation(_ rule: String) -> String {
        switch ReportReason(rawValue: rule) {
        case .spam: "Sending unwanted messages in bulk, scams or advertising."
        case .harassment: "Repeatedly targeting, insulting or threatening someone."
        case .inappropriate: "Sending sexual, violent or other content people didn't want."
        case .impersonation: "Posing as another person or organisation."
        case .childSafety: "Content or behaviour that puts children at risk."
        case .violence: "Threatening to hurt people."
        case .terrorism: "Promoting, supporting or planning terrorism or violent extremism."
        case .other, nil: "The account was reported and Relay found it broke the rules."
        }
    }
}

/// Gives RelayKit this iPhone's DeviceCheck tokens. The simulator has none.
enum DeviceCheckTokens {
    static func install() {
        Task { await RelayDeviceCheck.shared.setProvider { await generate() } }
    }

    nonisolated static func generate() async -> Data? {
        guard DCDevice.current.isSupported else { return nil }
        return try? await DCDevice.current.generateToken()
    }
}

/// A blocked iPhone's review request, kept in this iPhone's Keychain (not
/// the App Group, not wiped on sign-out) so it can be checked and redeemed
/// later, after a reinstall too.
nonisolated struct DeviceAppeal: Codable, Equatable {
    let id: String
    let secret: String

    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "app.relaymsg.device-appeal",
        kSecAttrAccount: "appeal",
    ]

    static func load() -> DeviceAppeal? {
        var q = query
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(DeviceAppeal.self, from: data)
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        SecItemDelete(Self.query as CFDictionary)
        var q = Self.query
        q[kSecValueData] = data
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func clear() {
        SecItemDelete(query as CFDictionary)
    }
}

struct AccountRestrictedView: View {
    let restriction: AccountRestriction
    @Environment(AppModel.self) private var model
    @State private var checking = false
    @State private var confirmingDelete = false
    @State private var confirmingSignOut = false
    @State private var deleting = false
    @State private var errorMessage: String?
    @State private var appeal = DeviceAppeal.load()
    @State private var appealStatus: String?
    @State private var writingAppeal = false

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: restriction == .suspended ? "hand.raised.fill" : DeviceName.current == "iPad" ? "nosign" : "iphone.slash")
                .font(.system(size: 52, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(restriction == .suspended ? "Account Suspended" : "This \(DeviceName.current) Can't Use Relay")
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
            Text(restriction == .suspended
                 ? "Relay has suspended this account after reports that it broke the rules. While it's suspended you can't send or receive messages or make calls.\n\nYou can still delete the account."
                 : "Relay has blocked this \(DeviceName.current) after an account on it broke the rules. Signing up or in again won't work on it, even after reinstalling the app.\n\nIf you got this \(DeviceName.current) second-hand, or think it's a mistake, you can ask for a review.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let rule = model.restrictionRule {
                VStack(spacing: 4) {
                    Text("Reason")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    Text(RestrictionRule.title(rule))
                        .font(.headline)
                    Text(RestrictionRule.explanation(rule))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                .padding(14)
                .frame(maxWidth: .infinity)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 14, style: .continuous))
                .accessibilityElement(children: .combine)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            if restriction == .deviceBanned, let line = appealLine {
                Text(line)
                    .font(.callout)
                    .multilineTextAlignment(.center)
            }
            VStack(spacing: 12) {
                if restriction == .deviceBanned {
                    if appeal == nil || appealStatus == "declined" {
                        Button {
                            writingAppeal = true
                        } label: {
                            Text("Request a Review").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(checking)
                    } else {
                        Button {
                            Task { await checkAppeal() }
                        } label: {
                            Group {
                                if checking { ProgressView() } else { Text("Check Again") }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(checking)
                    }
                }
                if restriction == .suspended, case .ready = model.phase {
                    Button {
                        Task { await checkAgain() }
                    } label: {
                        Group {
                            if checking { ProgressView() } else { Text("Check Again") }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(checking || deleting)

                    Button(role: .destructive) {
                        confirmingDelete = true
                    } label: {
                        Group {
                            if deleting { ProgressView() } else { Text("Delete Account") }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(checking || deleting)
                }
                Button(role: .destructive) {
                    confirmingSignOut = true
                } label: {
                    Text("Sign Out and Delete Data").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(deleting)
            }
        }
        .padding(28)
        .interactiveDismissDisabled()
        .task {
            if restriction == .deviceBanned, appeal != nil { await checkAppeal() }
        }
        .sheet(isPresented: $writingAppeal) {
            DeviceAppealForm { created in
                appeal = created
                appealStatus = "open"
                errorMessage = nil
            }
        }
        .confirmationDialog("Delete your Relay account?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Account", role: .destructive) { Task { await deleteAccount() } }
        } message: {
            Text("Your account, its devices and its messages on the server are erased, and this \(DeviceName.current) signs out. This can't be undone.")
        }
        .confirmationDialog("Delete Relay's data on this \(DeviceName.current)?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Delete Data and Sign Out", role: .destructive) {
                model.accountRestriction = nil
                model.signOut(removeFromServer: false)
            }
        } message: {
            Text("Messages that aren't in your encrypted message history backup can't be recovered afterwards.")
        }
    }

    private var appealLine: String? {
        guard appeal != nil else { return nil }
        switch appealStatus {
        case "open": return "Your review request is waiting. Check back later."
        case "declined": return "Your review request was declined."
        case "approved": return "Approved. Unblocking this \(DeviceName.current)…"
        default: return nil
        }
    }

    /// Checks the review request; an approved one unblocks this iPhone.
    private func checkAppeal() async {
        guard let appeal else { return }
        checking = true
        errorMessage = nil
        defer { checking = false }
        let api = RelayAPIClient(baseURL: RelayConfig.serverURL, credentials: nil, session: RelayTLS.sharedSession)
        do {
            let status = try await api.deviceAppealStatus(id: appeal.id, secret: appeal.secret)
            appealStatus = status
            guard status == "approved" || status == "redeemed" else { return }
            try await api.redeemDeviceAppeal(id: appeal.id, secret: appeal.secret)
            DeviceAppeal.clear()
            self.appeal = nil
            model.accountRestriction = nil
        } catch RelayAPIError.http(404, _) {
            // Gone (kept 180 days): ask again.
            DeviceAppeal.clear()
            self.appeal = nil
            appealStatus = nil
        } catch {
            errorMessage = FriendlyError.message(for: error)
        }
    }

    /// Asks the relay again; a lifted suspension clears the screen.
    private func checkAgain() async {
        guard case .ready(let service) = model.phase else { return }
        checking = true
        errorMessage = nil
        defer { checking = false }
        do {
            _ = try await service.apiClient.preKeyCounts()
            model.accountRestriction = nil
        } catch RelayAPIError.http(403, _) {
            errorMessage = "Still suspended."
        } catch {
            errorMessage = FriendlyError.message(for: error)
        }
    }

    private func deleteAccount() async {
        guard case .ready(let service) = model.phase else { return }
        deleting = true
        errorMessage = nil
        do {
            try await service.deleteAccount()
            model.accountRestriction = nil
            model.signOut(removeFromServer: false)
        } catch {
            errorMessage = "Couldn't delete your account: \(FriendlyError.message(for: error))"
            deleting = false
        }
    }
}

/// What the person writes when asking for a blocked iPhone to be reviewed.
private struct DeviceAppealForm: View {
    let onSent: (DeviceAppeal) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var sending = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("For example, where you got this \(DeviceName.current)", text: $message, axis: .vertical)
                        .lineLimit(4...10)
                } footer: {
                    Text("Relay reviews blocked devices by hand. The request comes from this \(DeviceName.current); Relay can't see who used it before.")
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Request a Review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if sending {
                        ProgressView()
                    } else {
                        Button("Send") { Task { await send() } }
                            .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || message.count > 1000)
                    }
                }
            }
        }
    }

    private func send() async {
        sending = true
        errorMessage = nil
        defer { sending = false }
        let api = RelayAPIClient(baseURL: RelayConfig.serverURL, credentials: nil, session: RelayTLS.sharedSession)
        do {
            let created = try await api.requestDeviceAppeal(message: message.trimmingCharacters(in: .whitespacesAndNewlines))
            let appeal = DeviceAppeal(id: created.id, secret: created.secret)
            appeal.save()
            onSent(appeal)
            dismiss()
        } catch RelayAPIError.http(409, _) {
            errorMessage = "This \(DeviceName.current) isn't blocked any more. Close this and try signing in again."
        } catch {
            errorMessage = FriendlyError.message(for: error)
        }
    }
}

