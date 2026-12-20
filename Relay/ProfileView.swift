//
//  ProfileView.swift
//  Relay
//
//  A person's full profile, apart from the chat settings sheet: a large
//  photo that opens full screen, name, @username, status, bio, the phone
//  number and email they chose to show, links and groups in common, with
//  Message, Voice and Video. Also shows your own profile as contacts see it.
//

import RelayKit
import SecureStorage
import SwiftUI

struct ProfileView: View {
    let service: MessagingService
    let account: String
    /// Inside a chat with this person: Message just closes the profile.
    var inChat = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(AppModel.self) private var model
    @Environment(CallManager.self) private var callManager
    @State private var photoExpanded = false
    @State private var copied: String?
    @State private var opening = false
    @Namespace private var photoNamespace

    private var isSelf: Bool { account == service.credentials.accountId }
    private var name: String {
        isSelf ? (service.myDisplayName ?? service.username ?? "You") : service.displayName(forAccount: account)
    }
    private var username: String? { isSelf ? service.username : service.username(forAccount: account) }
    private var photo: Data? { service.peerAvatarData(forAccount: account) }
    private var status: String { isSelf ? service.myStatus : service.peerStatus(forAccount: account) }
    private var bio: String { service.peerBio(forAccount: account) }
    private var phone: String? { service.peerPhone(forAccount: account) }
    private var email: String? { service.peerEmail(forAccount: account) }
    private var links: [ProfileLink] { service.peerLinks(forAccount: account) }
    private var groups: [(id: String, name: String)] { isSelf ? [] : service.mutualGroups(with: account) }
    private var blocked: Bool { !isSelf && service.isBlocked(account) }
    private var canMessage: Bool {
        inChat || service.directConversationId(withPeer: account) != nil || username != nil
    }

    var body: some View {
        List {
            header
            if !isSelf && !blocked { actions }
            if !bio.isEmpty {
                Section("Bio") {
                    Text(bio)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if phone != nil || email != nil { contactSection }
            if !links.isEmpty { linksSection }
            if !groups.isEmpty {
                Section(groups.count == 1 ? "1 Group in Common" : "\(groups.count) Groups in Common") {
                    ForEach(groups, id: \.id) { group in
                        HStack(spacing: 14) {
                            AvatarView(name: group.name, size: 30, imageData: service.group(for: group.id)?.avatarData)
                            Text(group.name)
                        }
                    }
                }
            }
            if isSelf {
                Section {
                } footer: {
                    Text("This is how your profile looks to people you chat with. Your phone number and email appear only if you turn them on in Edit Profile.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .modifier(ThemedPageBackground())
        .navigationTitle(isSelf ? "Your Profile" : name)
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if photoExpanded {
                ExpandedPhoto(name: name, imageData: photo, namespace: photoNamespace) {
                    withAnimation(.spring(duration: 0.35, bounce: 0.1)) { photoExpanded = false }
                }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        Section {
            VStack(spacing: 8) {
                Button {
                    withAnimation(.spring(duration: 0.4, bounce: 0.2)) { photoExpanded = true }
                } label: {
                    Group {
                        if let photo, let image = DecodedImageCache.image(for: photo) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 200, height: 200)
                                .clipShape(.rect(cornerRadius: 44, style: .continuous))
                        } else {
                            AvatarView(name: name, size: 160)
                        }
                    }
                    .matchedGeometryEffect(id: "photo", in: photoNamespace, isSource: !photoExpanded)
                    .opacity(photoExpanded ? 0 : 1)
                    .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(name)'s photo")
                .accessibilityHint("Shows it full screen")
                .padding(.bottom, 6)

                Text(name)
                    .font(.title.bold())
                    .multilineTextAlignment(.center)
                if let username {
                    Text("@\(username)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if !status.isEmpty {
                    Text(status)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .padding(.top, 2)
                }
                if blocked {
                    Label("Blocked", systemImage: "nosign")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.red)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var actions: some View {
        Section {
            HStack(spacing: 10) {
                InfoQuickAction(icon: "message.fill", label: "Message", isDisabled: !canMessage || opening) {
                    openChat()
                }
                InfoQuickAction(icon: "phone.fill", label: "Voice") {
                    dismiss()
                    Task { await callManager.startCall(peerAccount: account, peerName: name) }
                }
                InfoQuickAction(icon: "video.fill", label: "Video") {
                    dismiss()
                    Task { await callManager.startCall(peerAccount: account, peerName: name, kind: .video) }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    // MARK: Phone and email

    private var contactSection: some View {
        Section("Contact") {
            if let phone {
                contactRow(icon: "phone.fill", color: .green, title: "Phone",
                           value: PhoneNumbers.display(phone), copyValue: phone) {
                    Button { open("tel:\(phone)") } label: { Label("Call", systemImage: "phone") }
                    Button { open("sms:\(phone)") } label: { Label("Text", systemImage: "message") }
                }
            }
            if let email {
                contactRow(icon: "envelope.fill", color: .blue, title: "Email", value: email, copyValue: email) {
                    Button { open("mailto:\(email)") } label: { Label("Send Email", systemImage: "envelope") }
                }
            }
        }
    }

    /// A row whose menu offers the given actions and Copy.
    private func contactRow<Actions: View>(
        icon: String, color: Color, title: String, value: String, copyValue: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        Menu {
            actions()
            Button {
                SecurePasteboard.copy(copyValue)
                copied = copyValue
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if copied == copyValue { copied = nil }
                }
            } label: { Label("Copy", systemImage: "doc.on.doc") }
        } label: {
            HStack(spacing: 14) {
                SettingsIcon(systemName: icon, color: color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    Text(copied == copyValue ? "Copied" : value)
                        .foregroundStyle(copied == copyValue ? .green : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .tint(.primary)
    }

    private var linksSection: some View {
        Section("Links") {
            ForEach(links) { link in
                // Peer-supplied: only http(s) opens, never other schemes.
                if let url = ContactCardView.safeWebURL(link.url) {
                    Link(destination: url) { linkLabel(link, tappable: true) }
                } else {
                    linkLabel(link, tappable: false)
                }
            }
        }
    }

    private func linkLabel(_ link: ProfileLink, tappable: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                if !link.label.isEmpty { Text(link.label).foregroundStyle(.primary) }
                Text(link.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if tappable {
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Actions

    private func open(_ string: String) {
        guard let url = URL(string: string) else { return }
        openURL(url)
    }

    /// Opens the 1:1 chat, starting one by username if there's none yet.
    private func openChat() {
        if inChat {
            dismiss()
            return
        }
        if let id = service.directConversationId(withPeer: account) {
            dismiss()
            model.pendingNotificationConversationId = id
            return
        }
        guard let username else { return }
        opening = true
        Task {
            defer { opening = false }
            if let id = try? await service.startConversation(username: username) {
                dismiss()
                model.pendingNotificationConversationId = id
            }
        }
    }
}

/// A profile pushed as a sheet of its own (from lists outside a chat).
struct ProfileSheet: View {
    let service: MessagingService
    let account: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ProfileView(service: service, account: account)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}

/// The account a profile sheet is showing.
struct ProfileTarget: Identifiable, Hashable {
    let account: String
    var id: String { account }
}
