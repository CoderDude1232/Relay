//
//  CallIntentHandler.swift
//  Relay
//
//  "Call Mum on Relay" (Siri), and calling back from the Phone app's Recents
//  or a contact's card. Only works for people whose contact the user matched
//  in Find Contacts: the number on the request is looked up in those links,
//  never sent to the relay.
//

import Intents
import SecureStorage
import UIKit

/// Siri may call in on any thread, so the class is nonisolated and hops to the
/// main actor for app state.
nonisolated final class CallIntentHandler: NSObject, INStartCallIntentHandling, @unchecked Sendable {
    private weak var appDelegate: AppDelegate?

    init(appDelegate: AppDelegate) { self.appDelegate = appDelegate }

    func resolveContacts(
        for intent: INStartCallIntent,
        with completion: @escaping ([INStartCallContactResolutionResult]) -> Void
    ) {
        let people = intent.contacts ?? []
        Task { @MainActor in
            guard !people.isEmpty else { completion([.needsValue()]); return }
            guard let service = await Self.readyService(appDelegate) else {
                completion(people.map { _ in .unsupported() })
                return
            }
            completion(people.map { person in
                Self.account(for: person, service: service) != nil ? .success(with: person) : .unsupported()
            })
        }
    }

    func handle(intent: INStartCallIntent, completion: @escaping (INStartCallIntentResponse) -> Void) {
        // The call starts in the app (CallKit needs it in the foreground for an
        // outgoing call); onContinueUserActivity picks this intent up.
        let activity = NSUserActivity(activityType: NSStringFromClass(INStartCallIntent.self))
        completion(INStartCallIntentResponse(code: .continueInApp, userActivity: activity))
    }

    /// The Relay account a Siri or Recents person refers to, by a phone number
    /// saved on a linked contact, or by the chat id a donation carried.
    @MainActor
    static func account(for person: INPerson, service: MessagingService) -> String? {
        if let id = person.customIdentifier,
           let conv = service.conversations.first(where: { $0.id == id && !$0.isGroup }) {
            return conv.peerAccount
        }
        guard let handle = person.personHandle, let value = handle.value,
              handle.type == .phoneNumber || handle.type == .unknown,
              let e164 = PhoneNumbers.e164(value)
        else { return nil }
        return service.account(forLinkedPhone: e164)
    }

    /// Starts the call an INStartCallIntent asked for (Recents, Contacts, Siri).
    @MainActor
    static func startCall(from intent: INStartCallIntent, appDelegate: AppDelegate?) async {
        guard let appDelegate, let service = await readyService(appDelegate),
              let account = (intent.contacts ?? []).lazy.compactMap({ account(for: $0, service: service) }).first
        else { return }
        let kind: CallKind = intent.callCapability == .videoCall ? .video : .audio
        if let conv = service.conversations.first(where: { $0.peerAccount == account && !$0.isGroup }) {
            appDelegate.model?.pendingNotificationConversationId = conv.id
        }
        await appDelegate.callManager.startCall(
            peerAccount: account, peerName: service.displayName(forAccount: account), kind: kind)
    }

    /// The messaging service once the app has finished starting (up to 10 s).
    @MainActor
    private static func readyService(_ appDelegate: AppDelegate?) async -> MessagingService? {
        for _ in 0..<40 {
            if let model = appDelegate?.model, case .ready(let service) = model.phase { return service }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }
}
