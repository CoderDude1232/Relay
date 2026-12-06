//
//  PendingCalls.swift
//  RelayCore
//
//  Call signals the NSE decrypted, kept in the kv table for the app to
//  replay once the VoIP push wakes it. The NSE writes them; the app reads
//  and deletes them (`MessagingService.replayPendingCallOffers`).
//

import Foundation
import SecureStorage

/// A 1:1 OFFER or a GROUP_RING. Only older builds wrote these; the app still
/// replays any left over.
struct PendingCallOffer: Codable {
    let callId: String
    let callerAccount: String
    let sdp: String
    var isGroupRing: Bool? = nil
    var groupId: String? = nil
    var ice: String? = nil
    var participants: [String]? = nil
}

/// Every call signal the NSE decrypted (OFFER, ICE, GROUP_RING, mesh
/// messages...), kept in arrival order. Without the ICE candidates a call
/// answered from the lock screen can't connect.
struct PendingCallMessage: Codable {
    let callId: String
    let type: CallInfo.CallType
    let sdp: String
    let ice: String
    let callerAccount: String
    let groupId: String
    let targetAccount: String
    let participants: [String]
    let receivedAt: Int64
}

public enum PendingCallStore {
    static let offerPrefix = "pending-call-offer:"
    static let messagePrefix = "pending-call-msg:"
    /// A call signal older than this is moot.
    public static let maxAgeMs: Int64 = 120_000

    /// Saves a signal for the app to replay. Keys start with the zero-padded
    /// time, so they sort in arrival order.
    public static func save(_ call: CallInfo, in storage: SecureStore, now: Date = Date()) {
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let message = PendingCallMessage(
            callId: call.callId, type: call.type, sdp: call.sdp, ice: call.ice,
            callerAccount: call.callerAccount, groupId: call.groupId,
            targetAccount: call.targetAccount, participants: call.participants, receivedAt: ms
        )
        guard let data = try? JSONEncoder().encode(message) else { return }
        let key = messagePrefix + String(format: "%015lld-", ms) + UUID().uuidString
        try? storage.database.run("INSERT INTO kv (key, value) VALUES (?, ?)", [.text(key), .blob(data)])
    }

    /// Leftover offers from older builds, as the calls they start.
    public static func offers(in storage: SecureStore) -> [(key: String, call: CallInfo)] {
        let rows = (try? storage.database.query(
            "SELECT key, value FROM kv WHERE key LIKE ?", [.text(offerPrefix + "%")]
        )) ?? []
        return rows.compactMap { row in
            guard let key = row.first?.string,
                  let data = row.dropFirst().first?.data,
                  let offer = try? JSONDecoder().decode(PendingCallOffer.self, from: data)
            else { return nil }
            let isGroupRing = offer.isGroupRing == true
            return (key, CallInfo(
                callId: offer.callId,
                type: isGroupRing ? .groupRing : .offer,
                sdp: offer.sdp,
                ice: offer.ice ?? "",
                callerAccount: offer.callerAccount,
                groupId: offer.groupId ?? "",
                participants: offer.participants ?? []
            ))
        }
    }

    /// Saved signals in arrival order. `call` is nil for a row that doesn't
    /// decode or is too old to matter; the caller deletes those too.
    public static func messages(in storage: SecureStore, now: Date = Date()) -> [(key: String, call: CallInfo?)] {
        let rows = (try? storage.database.query(
            "SELECT key, value FROM kv WHERE key LIKE ? ORDER BY key", [.text(messagePrefix + "%")]
        )) ?? []
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        return rows.compactMap { row in
            guard let key = row.first?.string else { return nil }
            guard let data = row.dropFirst().first?.data,
                  let m = try? JSONDecoder().decode(PendingCallMessage.self, from: data),
                  nowMs - m.receivedAt < maxAgeMs
            else { return (key, nil) }
            return (key, CallInfo(
                callId: m.callId, type: m.type, sdp: m.sdp, ice: m.ice, callerAccount: m.callerAccount,
                groupId: m.groupId, targetAccount: m.targetAccount, participants: m.participants
            ))
        }
    }

    public static func remove(_ key: String, from storage: SecureStore) {
        try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text(key)])
    }
}
