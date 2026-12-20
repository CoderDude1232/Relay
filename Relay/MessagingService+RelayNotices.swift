//
//  MessagingService+RelayNotices.swift
//  Relay
//
//  Account-activity notices posted to the official, read-only Relay chat.
//  Most are local to the device where the event happened; device link/unlink
//  and sign-in changes (noteAccountChange) reach every device because the
//  relay announces those.
//

import Foundation

extension MessagingService {
    /// The relay's AccountNotice: how the account signs in changed, on another
    /// of its devices.
    func noteAccountChange(kind: String, timeMs: Int64) {
        let what: String
        switch kind {
        case "passkey_added": what = "A passkey was added to your account"
        case "passkey_removed": what = "A passkey was removed from your account"
        case "recovery_key_set": what = "A new recovery key was made for your account"
        case "recovery_key_removed": what = "Your account's recovery key was turned off"
        case "account_password_set": what = "Your account password was changed"
        case "email_removed": what = "The email address was removed from your account"
        case "email_changed": what = "Your account's email address was changed"
        case "phone_added": what = "A phone number was added to your account"
        case "phone_removed": what = "The phone number was removed from your account"
        default: what = "How your account signs in was changed"
        }
        let when = Date(timeIntervalSince1970: TimeInterval(timeMs) / 1000)
            .formatted(date: .abbreviated, time: .shortened)
        postRelayNotice("\(what) from another of your devices (\(when)). If this wasn't you, someone has access to one of your devices: remove it in Profile → Linked Devices, then check your passkeys, recovery key and account password.")
    }

    /// The Relay team's update on a report this account filed.
    func noteReportUpdate(ref: String, status: String, reportedUsername: String) {
        let ref = String(ref.prefix(8).filter { $0.isLetter || $0.isNumber })
        // Usernames are a-z, 0-9 and ._- on the relay; keep only those.
        let cleaned = String(reportedUsername.prefix(64).filter { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) })
        let name = cleaned.isEmpty ? nil : "@\(cleaned)"
        let which = name.map { "your report about \($0) (ref \(ref))" } ?? "your report (ref \(ref))"
        let replyHint = relayTeamChat ? " If you have questions, reply here." : ""
        switch status {
        case "reviewing":
            postRelayNotice("Update on \(which): we're looking into it.\(replyHint)")
        case "actioned":
            postRelayNotice("Update on \(which): we've taken action. Thanks for helping keep Relay safe.\(replyHint)")
        case "no_action":
            postRelayNotice("Update on \(which): we reviewed it and didn't take action this time. If it happens again, you can report it again or block them.\(replyHint)")
        default:
            postRelayNotice("There's an update on \(which).\(replyHint)")
        }
    }

    /// Confirms a report was sent, in the Relay chat where its updates arrive.
    func noteReportSent(aboutAccount account: String) {
        let who = displayName(forAccount: account)
        postRelayNotice(relayTeamChat
            ? "We received your report about \(who). We'll post updates on it here, and the Relay team may message you here if we need more detail."
            : "We received your report about \(who). We'll post updates on it here.")
    }

    func noteAccountCreated(username: String) {
        postRelayNotice("Your account @\(username) was created on this device. Your messages are end-to-end encrypted — not even Relay can read them.")
    }

    func noteSignedIn(username: String) {
        postRelayNotice("You signed in to @\(username) on this device. Any other devices signed in to this account were signed out — to use Relay on more than one device, add them with Link Device. If this wasn't you, someone can get into your email or phone number: turn on two-step verification in Settings → Account.")
    }

    func noteUsernameChanged(from old: String?, to new: String) {
        if let old, !old.isEmpty, old != new {
            postRelayNotice("Your username changed from @\(old) to @\(new). Links and QR codes with @\(old) no longer work, and someone else could claim it.")
        } else {
            postRelayNotice("Your username is now @\(new).")
        }
    }
}
