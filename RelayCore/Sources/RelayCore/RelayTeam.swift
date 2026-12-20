//
//  RelayTeam.swift
//  RelayCore
//
//  The official Relay Team account: a real account, run in the Relay app on
//  the team's own devices, so its chats are end-to-end encrypted like any
//  other. Its id is built into the app, and only that id gets the official
//  chat and the checkmark: a name, a profile or the relay itself can't make
//  another account look official.
//

import Foundation

public enum RelayTeam {
    /// The Relay Team account's id; nil until the account exists, which keeps
    /// the Relay chat local and read-only.
    public static let accountId: String? = "54f4cdf7-c120-47dc-b382-0b6fa1284a81"

    public static func isTeam(_ account: String) -> Bool {
        guard let accountId else { return false }
        return account == accountId
    }
}
