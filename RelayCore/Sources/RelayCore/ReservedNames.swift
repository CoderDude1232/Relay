//
//  ReservedNames.swift
//  RelayCore
//
//  Names nobody may use as a username or display name: what the app calls
//  you and its own chats ("You", "Relay", "Note to Self") and names that
//  would pass for staff or the system. Must match the relay's
//  server/internal/store/reserved_names.go, which enforces it for usernames.
//  Names that sexualise children or promote terrorism are refused the same
//  way (blockedParts, matching server/internal/store/name_filter.go); for
//  display names this is the only check, since the relay never sees them.
//

import Foundation

public enum ReservedNames {
    static let names: Set<String> = [
        "you", "me", "myself", "self", "note", "notes",
        "notetoself", "notestoself", "savedmessages",
        "system", "admin", "administrator", "support", "help",
        "helpdesk", "official", "team", "staff", "moderator",
        "mod", "security", "safety", "root", "null", "nil",
        "undefined", "unknown", "deleted", "deletedaccount",
        "anonymous", "everyone", "all", "here",
    ]

    /// Matched anywhere in the normalized name; short on purpose so real
    /// people aren't caught. Keep in step with name_filter.go.
    static let blockedParts: [String] = [
        "pedo", "paedo", "pedophil", "paedophil", "childporn", "childsex", "kidporn",
        "kiddieporn", "kiddyporn", "jailbait", "preteen", "pthc", "lolicon", "shotacon",
        "underagesex", "underagegirl", "underageboy", "underagenude", "teensex",
        "minorsex", "sellingcp", "buycp", "cpforsale", "cpseller", "cptrade",
        "alqaeda", "alqaida", "islamicstate", "daesh", "jihadi", "heilhitler", "hitler",
        "siegheil", "whitepower", "whitegenocide", "racewar", "kukluxklan", "kkk",
        "atomwaffen", "neonazi", "naziparty", "schoolshooter", "massshooter",
    ]

    /// Ordinary words containing a blocked part, removed before matching.
    static let allowedParts: [String] = ["torpedo", "pedometer", "pedolog", "ppedo"]

    private static let lookAlikes: [Character: Character] = [
        "0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "7": "t", "8": "b", "9": "g",
        "$": "s", "@": "a", "|": "l",
    ]

    /// Lower case, look-alike digits read as letters, everything but a–z
    /// dropped (accents folded first), so "Note To Self", "re1ay" and
    /// "Y.o.u" all compare equal to the reserved form.
    static func normalized(_ name: String) -> String {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        return String(folded.compactMap { ch -> Character? in
            let c = lookAlikes[ch] ?? ch
            return ("a"..."z").contains(c) ? c : nil
        })
    }

    /// Whether the name contains a blocked part.
    public static func isBlocked(_ name: String) -> Bool {
        var n = normalized(name)
        for ok in allowedParts { n = n.replacingOccurrences(of: ok, with: "") }
        return blockedParts.contains { n.contains($0) }
    }

    /// Reserved or blocked: either way nobody may use it.
    public static func isReserved(_ name: String) -> Bool {
        if isBlocked(name) { return true }
        let n = normalized(name)
        let ln = n.replacingOccurrences(of: "i", with: "l")
        return names.contains(n) || names.contains(ln) || n.hasPrefix("relay") || ln.hasPrefix("relay")
    }
}
