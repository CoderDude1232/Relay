//
//  IncomingContext+Store.swift
//  RelayCore
//
//  `IncomingContext` read straight from the shared database and App Group
//  defaults, for the NSE, which has no app state in memory.
//

import Foundation
import SecureStorage

extension IncomingContext {
    public static func stored(
        in storage: SecureStore,
        account: RelayAccount,
        appGroupId: String = RelayStore.appGroupId
    ) -> IncomingContext {
        let defaults = UserDefaults(suiteName: appGroupId)
        let panicHidden = PanicHiddenChats.load()
        let blocked = RelayStore.blockedAccounts(in: storage)
        func callerName(_ account: String) -> String? {
            let username = (try? storage.database.query(
                "SELECT peer_username FROM conversations WHERE peer_account = ?", [.text(account)]
            ).first?.first?.string) ?? nil
            return DisplayNames.resolve(account: account, username: username, in: storage)
        }
        return IncomingContext(
            previewLevel: PreviewLevel(defaults: defaults),
            ownUsername: account.username,
            isBlocked: { blocked.contains($0) },
            isMuted: { RelayStore.isConversationMuted($0, defaults: defaults) },
            isPanicHidden: { !$0.isEmpty && panicHidden.contains($0) },
            conversation: { conversationFacts($0, in: storage) },
            displayName: callerName,
            acceptedDirectChat: { account in
                (try? storage.database.query(
                    "SELECT id FROM conversations WHERE peer_account = ? AND group_id IS NULL AND accepted = 1",
                    [.text(account)]
                ))?.first?.first?.string
            },
            callLinkSecret: { CallLinkRecords.secret(forCallId: $0, defaults: defaults) }
        )
    }

    static func conversationFacts(_ id: String, in storage: SecureStore) -> ConversationFacts? {
        guard !id.isEmpty,
              let row = (try? storage.database.query(
                  """
                  SELECT accepted, hide_previews, require_biometric_chat, disappearing_seconds,
                         peer_account, peer_username
                  FROM conversations WHERE id = ?
                  """,
                  [.text(id)]
              ).first) ?? nil
        else { return nil }
        return ConversationFacts(
            isRequest: (row[0].int64 ?? 1) == 0,
            hidesPreviews: (row[1].int64 ?? 0) != 0 || (row[2].int64 ?? 0) != 0,
            disappears: (row[3].int64 ?? 0) > 0,
            title: DisplayNames.resolve(account: row[4].string ?? "", username: row[5].string, in: storage)
        )
    }
}
