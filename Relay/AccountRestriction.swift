//
//  AccountRestriction.swift
//  Relay
//

import DeviceCheck
import RelayKit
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

struct AccountRestrictedView: View {
    let restriction: AccountRestriction
    @Environment(AppModel.self) private var model
    @State private var checking = false
    @State private var confirmingDelete = false
    @State private var confirmingSignOut = false
    @State private var deleting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: restriction == .suspended ? "hand.raised.fill" : "iphone.slash")
                .font(.system(size: 52, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(restriction == .suspended ? "Account Suspended" : "This iPhone Can't Use Relay")
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
            Text(restriction == .suspended
                 ? "Relay has suspended this account after reports that it broke the rules. While it's suspended you can't send or receive messages or make calls.\n\nYou can still delete the account."
                 : "Relay has blocked this iPhone after an account on it broke the rules. Signing up or in again won't work on it, even after reinstalling the app.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            VStack(spacing: 12) {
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
        .confirmationDialog("Delete your Relay account?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Account", role: .destructive) { Task { await deleteAccount() } }
        } message: {
            Text("Your account, its devices and its messages on the server are erased, and this iPhone signs out. This can't be undone.")
        }
        .confirmationDialog("Delete Relay's data on this iPhone?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Delete Data and Sign Out", role: .destructive) {
                model.accountRestriction = nil
                model.signOut(removeFromServer: false)
            }
        } message: {
            Text("Messages that aren't in your encrypted message history backup can't be recovered afterwards.")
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
