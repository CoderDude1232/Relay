//
//  DisplayNames.swift
//  RelayCore
//
//  The name shown for an account: nickname, Contacts name, profile display
//  name, then username. The app and notification service extension both use it.
//

import Foundation
import SecureStorage

public enum DisplayNames {
    public static let contactLinkPrefix = "contact-link:"

    /// The user's nickname for `account` (kv `nick:<account>`, UTF-8).
    public static func nickname(forAccount account: String, in storage: SecureStore) -> String? {
        guard !account.isEmpty,
              let value = (try? storage.database.query(
                  "SELECT value FROM kv WHERE key = ?", [.text("nick:\(account)")]
              ).first?.first) ?? nil
        else { return nil }
        return value.data.flatMap { String(bytes: $0, encoding: .utf8) } ?? value.string
    }

    /// The display name from the peer's own profile, if set.
    public static func profileName(forAccount account: String, in storage: SecureStore) -> String? {
        guard !account.isEmpty else { return nil }
        let name = (try? storage.database.query(
            "SELECT display_name FROM profiles WHERE account_id = ?", [.text(account)]
        ).first?.first?.string) ?? nil
        return name?.isEmpty == false ? name : nil
    }

    /// Nickname, Contacts name, profile name, then `username`.
    public static func resolve(account: String, username: String?, in storage: SecureStore) -> String? {
        pick(nickname: nickname(forAccount: account, in: storage),
             linkedContactName: linkedContactName(forAccount: account, in: storage),
             profileName: profileName(forAccount: account, in: storage),
             username: username)
    }

    /// The order itself.
    public static func pick(nickname: String?, linkedContactName: String? = nil,
                            profileName: String?, username: String?) -> String? {
        if let nickname, !nickname.isEmpty { return nickname }
        if let linkedContactName, !linkedContactName.isEmpty { return linkedContactName }
        if let profileName, !profileName.isEmpty { return profileName }
        return username
    }

    private static func linkedContactName(forAccount account: String, in storage: SecureStore) -> String? {
        guard !account.isEmpty,
              let data = (try? storage.database.query(
                  "SELECT value FROM kv WHERE key = ?", [.text(contactLinkPrefix + account)]
              ).first?.first?.data) ?? nil
        else { return nil }
        return (try? JSONDecoder().decode(LinkedContactName.self, from: data))?.name
    }

    /// The name in the app's existing ContactLink record. The other fields
    /// aren't used to decide how to label a notification.
    private struct LinkedContactName: Decodable {
        let name: String
    }
}
