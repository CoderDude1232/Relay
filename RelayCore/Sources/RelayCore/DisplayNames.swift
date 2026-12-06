//
//  DisplayNames.swift
//  RelayCore
//
//  The name shown for an account: nickname, then profile display name, then
//  username. The app (`MessagingService.displayName`) and the NSE both use it,
//  so a chat reads the same in the app and on the lock screen.
//

import Foundation
import SecureStorage

public enum DisplayNames {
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

    /// Nickname, then profile name, then `username`. Never any part of the
    /// account id.
    public static func resolve(account: String, username: String?, in storage: SecureStore) -> String? {
        pick(nickname: nickname(forAccount: account, in: storage),
             profileName: profileName(forAccount: account, in: storage),
             username: username)
    }

    /// The order itself.
    public static func pick(nickname: String?, profileName: String?, username: String?) -> String? {
        if let nickname, !nickname.isEmpty { return nickname }
        if let profileName, !profileName.isEmpty { return profileName }
        return username
    }
}
