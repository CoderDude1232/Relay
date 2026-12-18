//
//  ContactSyncView.swift
//  Relay
//
//  Matches address book emails and phone numbers against Relay accounts with
//  blinded discovery.
//  Runs only when the user taps "Find contacts on Relay", after a one-time
//  consent prompt.
//

import Contacts
import RelayKit
import SecureStorage
import SwiftUI
import UIKit

struct ContactSyncView: View {
    let service: MessagingService

    @Environment(AppModel.self) private var model
    @State private var status: SyncStatus = .idle
    @State private var matches: [ContactMatch] = []
    @State private var denied = false
    @State private var startingAccountId: String?
    @State private var messageError: String?
    @State private var showingConsent = false
    @State private var showingInvite = false

    enum SyncStatus: Equatable { case idle, loading, done, failed(String) }

    var body: some View {
        List {
            Section {
                SettingsHero(systemName: "person.crop.circle.badge.checkmark", color: .teal,
                             message: "See which of your contacts already use Relay, and message them straight away.")
                    .settingsBareRow()
                SettingsPrimaryButton(title: status == .done ? "Check Again" : "Find Contacts on Relay",
                                      systemName: "magnifyingglass", color: .teal,
                                      working: status == .loading) {
                    requestSync()
                }
                .settingsBareRow()
            } footer: {
                Text(ContactDiscoveryConsent.summary)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
            }

            if denied {
                Section {
                    Label("Relay can't see your contacts. Turn on Contacts for Relay in Settings.", systemImage: "person.slash")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                    Button("Open Settings") { openAppSettings() }.tint(.primary)
                }
            }

            if case .failed(let message) = status {
                Section {
                    ContentUnavailableView {
                        Label("Couldn't Check Contacts", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Try Again") { Task { await sync() } }
                            .buttonStyle(.bordered)
                    }
                }
                .listRowBackground(Color.clear)
            }

            if status == .done && matches.isEmpty && !denied {
                Section {
                    ContentUnavailableView {
                        Label("No Contacts on Relay Yet", systemImage: "person.2")
                    } description: {
                        Text("Invite the people you talk to, and they'll show up here.")
                    } actions: {
                        Button("Invite Friends") { showingInvite = true }
                            .buttonStyle(.bordered)
                    }
                }
                .listRowBackground(Color.clear)
            }

            if !matches.isEmpty {
                Section("On Relay") {
                    ForEach(matches) { match in
                        HStack(spacing: 14) {
                            AvatarView(name: match.contactName, size: 44, imageData: match.avatarData)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(match.contactName).font(.body.weight(.medium))
                                Text("@\(match.username)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if match.hasConversation {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                    .accessibilityLabel("Chat started")
                            } else {
                                if startingAccountId == match.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Button("Message") { startConversation(match) }.tint(.primary)
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(startingAccountId != nil)
                                }
                            }
                        }
                    }
                }
            }
        }
        .modifier(ThemedPageBackground())
        .navigationTitle("Contact Syncing")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Find Contacts on Relay?", isPresented: $showingConsent) {
            Button("Find Contacts") {
                ContactDiscoveryConsent.grant()
                Task { await sync() }
            }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text(ContactDiscoveryConsent.summary)
        }
        .sheet(isPresented: $showingInvite) {
            InviteShareSheet(username: service.username)
                .ignoresSafeArea()
        }
        .alert("Couldn't Start Chat", isPresented: Binding(
            get: { messageError != nil },
            set: { if !$0 { messageError = nil } }
        )) {
            Button("OK", role: .cancel) { messageError = nil }
        } message: {
            Text(messageError ?? "")
        }
    }

    private func startConversation(_ match: ContactMatch) {
        guard startingAccountId == nil else { return }
        startingAccountId = match.id
        Task {
            defer { startingAccountId = nil }
            do {
                let conversationId = try await service.startConversation(username: match.username)
                if let i = matches.firstIndex(where: { $0.id == match.id }) {
                    matches[i].hasConversation = true
                }
                // Same path as a notification tap: switches to Chats and opens it.
                model.pendingNotificationConversationId = conversationId
            } catch {
                messageError = FriendlyError.message(for: error)
            }
        }
    }

    /// Asks for consent the first time; the answer is remembered.
    private func requestSync() {
        if ContactDiscoveryConsent.isGranted {
            Task { await sync() }
        } else {
            showingConsent = true
        }
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func sync() async {
        status = .loading
        denied = false
        switch await ContactFinder.find(service: service) {
        case .denied:
            denied = true
            status = .done
        case .failed(let message):
            matches = []
            status = .failed(message)
        case .found(let found):
            matches = found
            status = .done
        }
    }
}

extension ContactDiscoveryConsent {
    /// The consent prompt in plain words; `explanation` has the technical detail.
    static let summary = "Relay checks which of your contacts use Relay. Their numbers and emails are scrambled on your phone first, and your contacts are never kept on our servers. This only happens when you tap Find Contacts."
}

/// A contact from the address book who is on Relay.
struct ContactMatch: Identifiable {
    let id: String          // accountId
    let contactName: String
    let username: String
    let avatarData: Data?
    var hasConversation: Bool
}

/// Reads the address book (asking for access the first time) and finds which
/// contacts are on Relay with one blinded check. The caller asks for consent
/// first (ContactDiscoveryConsent).
enum ContactFinder {
    enum Outcome { case denied, failed(String), found([ContactMatch]) }

    @MainActor
    static func find(service: MessagingService) async -> Outcome {
        let store = CNContactStore()
        let authStatus = CNContactStore.authorizationStatus(for: .contacts)
        if authStatus == .notDetermined {
            guard (try? await store.requestAccess(for: .contacts)) == true else { return .denied }
        } else if authStatus == .denied || authStatus == .restricted {
            return .denied
        }

        // Enumeration is synchronous and slow, so do it off the main thread.
        let contacts = await Task.detached(priority: .userInitiated) { AddressBookContact.readAll() }.value

        // Every email and number, each with the first contact that has it.
        var contactFor: [String: AddressBookContact] = [:]
        for contact in contacts {
            for identifier in contact.emails + contact.phones where contactFor[identifier] == nil {
                contactFor[identifier] = contact
            }
        }

        // One blinded pass: the relay never sees plaintext emails or numbers, and contacts
        // who aren't on Relay reveal nothing.
        let existingAccountIds = Set(service.conversations.map { $0.peerAccount })
        let discovered: [(email: String, accountId: String, username: String)]
        do {
            discovered = try await service.discoverContacts(emails: Array(contactFor.keys))
        } catch {
            // A 503 or network failure is not an empty result; offer a retry.
            return .failed(FriendlyError.message(for: error))
        }
        // Remember which contact each account is, for names, photos and calls.
        service.saveContactLinks(AddressBookContact.links(
            for: contacts,
            matchedIdentifiers: Dictionary(discovered.map { ($0.email, $0.accountId) }, uniquingKeysWith: { a, _ in a })
        ))
        var seenAccounts = Set<String>()
        let uniqueMatches = discovered.filter { seenAccounts.insert($0.accountId).inserted }
        var found = uniqueMatches.map { match in
            let contact = contactFor[match.email]
            let name = contact.map { $0.name.isEmpty ? PhoneNumbers.display(match.email) : $0.name }
            return ContactMatch(
                id: match.accountId,
                contactName: name ?? match.username,
                username: match.username,
                avatarData: contact?.thumbnail,
                hasConversation: existingAccountIds.contains(match.accountId)
            )
        }
        // Existing conversations first, then alphabetical.
        found.sort {
            if $0.hasConversation != $1.hasConversation { return $0.hasConversation }
            return $0.contactName < $1.contactName
        }
        return .found(found)
    }
}
