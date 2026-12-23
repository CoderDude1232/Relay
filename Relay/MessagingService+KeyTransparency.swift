//
//  MessagingService+KeyTransparency.swift
//  Relay
//
//  Checks contacts' identity keys against the relay's key directory, keeps the
//  directory's history honest (each new head must extend the last one we saw),
//  and watches our own account for keys this device didn't make. See
//  docs/KEY_TRANSPARENCY.md.
//

import Foundation
import RelayCore
import RelayKit
import SecureStorage

extension MessagingService {
    enum TransparencyStatus: Equatable {
        /// The key we use for them is the one the directory publishes.
        case verified
        /// The directory lists a different key: someone may be intercepting.
        case mismatch
        /// The directory lists no key: they're signed out everywhere. Nothing
        /// contradicts the key we hold, and there's no one to encrypt to.
        case signedOut
        /// Couldn't check (offline, or nothing published yet).
        case unavailable
    }

    private static let headKey = "kt.head"
    private static let monitorAtKey = "kt.monitor.at"
    private static let monitorBaselineKey = "kt.monitor.baseline"
    private static let historyAlarmKey = "kt.history.alarmed"
    private static let witnessAtKey = "kt.witness.at"

    /// The identity key the safety number is computed from: the newest device's.
    private func currentIdentityKey(of peer: String) -> Data? {
        guard let deviceId = try? storage.signalStore.newestIdentityDeviceId(address: peer) else { return nil }
        return (try? storage.database.query(
            "SELECT identity_key FROM remote_identities WHERE address = ? AND device_id = ?",
            [.text(peer), .integer(Int64(deviceId))]
        ).first?.first?.data) ?? nil
    }

    /// Checks `peer`'s key against the directory and records the result. A key
    /// changed in the last minute may not be published yet, so a mismatch is
    /// checked again before it counts.
    ///
    /// `refetchDevices` asks the relay for their current devices when the
    /// directory doesn't list the key we hold: someone who signed in again has
    /// a new one, and ours is only out of date. `devicesServed` says the relay
    /// has just given us devices for them, so listing no key is a contradiction.
    @discardableResult
    func refreshTransparency(peer: String, refetchDevices: Bool = false,
                             devicesServed: Bool = false) async -> TransparencyStatus {
        guard peer != credentials.accountId, peer != Self.relayLocalAccount,
              var key = currentIdentityKey(of: peer)
        else { return .unavailable }
        var served = devicesServed
        var status = await lookUp(peer: peer, key: key)
        if refetchDevices, status == .mismatch || status == .signedOut {
            do {
                try await refreshSessions(withPeer: peer)
                served = true
            } catch is SafetyNumberChangedError {
                served = true
            } catch let error where Self.isRecipientSignedOut(error) {
                if status == .signedOut { keepNewestIdentityOnly(of: peer) }
            } catch {
                safetyLog.warning("fetching current devices for \(DebugLog.shared.tag(peer: peer)) failed: \(error)")
            }
            if let current = currentIdentityKey(of: peer), current != key || served {
                key = current
                status = await lookUp(peer: peer, key: key)
            }
        }
        if status == .mismatch || (status == .signedOut && served) {
            safetyLog.info("directory \(String(describing: status)) for \(logTags(peer, key)), devices served \(served); checking again in 75 s")
            try? await Task.sleep(for: .seconds(75))
            if currentIdentityKey(of: peer) == key { status = await lookUp(peer: peer, key: key) }
            if status == .signedOut, served { status = .mismatch }
        }
        record(status, peer: peer, key: key)
        return status
    }

    /// "c-… k-…": the contact and key tags for a debug-log line.
    private func logTags(_ peer: String, _ key: Data) -> String {
        "\(DebugLog.shared.tag(peer: peer)) \(DebugLog.shared.tag(key: key))"
    }

    /// Drops the keys of a signed-out contact's older devices, which otherwise
    /// look like devices that disagree: with no current devices to compare
    /// against, nothing else would ever clear them. A newest key we haven't
    /// accepted still shows as changed.
    private func keepNewestIdentityOnly(of peer: String) {
        guard let newest = try? storage.signalStore.newestIdentityDeviceId(address: peer) else { return }
        try? storage.signalStore.pruneIdentities(address: peer, keepingDeviceIds: [newest])
        refreshConversations()
    }

    private func lookUp(peer: String, key: Data) async -> TransparencyStatus {
        let seen = seenState(Self.peerStateKey(peer))
        do {
            // Anonymous when we hold their access key. A rejected key was
            // rotated (they blocked someone): forget it and ask signed, as the
            // bundle fetch does, or the check would fail until they message us.
            let since = seen?.version ?? 0
            let lookup: KeyTransparency.Lookup
            if let accessKey = knownAccessKey(peer) {
                do {
                    lookup = try await apiClient.keyTransparencyLookup(account: peer, since: since, accessKey: accessKey)
                } catch RelayAPIError.http(status: 403, _) {
                    rememberAccessKey(nil, for: peer)
                    lookup = try await apiClient.keyTransparencyLookup(account: peer, since: since)
                }
            } else {
                lookup = try await apiClient.keyTransparencyLookup(account: peer, since: since)
            }
            guard await acceptHead(lookup.head) else {
                safetyLog.warning("directory head rejected (lookup for \(DebugLog.shared.tag(peer: peer)))")
                return .mismatch
            }
            let signedOut = KeyTransparency.listsNoKeys(lookup)
            try KeyTransparency.verify(lookup, account: peer, key: signedOut ? nil : key,
                                       signPublicKeys: trustedSignKeys())
            // Their history must have grown from what we accepted before, so a
            // key shown once and later swapped back doesn't go unnoticed.
            if let seen {
                try KeyTransparency.verifyExtends(version: seen.version, chain: seen.chain, lookup: lookup)
            }
            storeSeenState(Self.peerStateKey(peer), version: lookup.version, chain: KeyTransparency.latestChain(lookup))
            keyTransparencyCheckedAt[peer] = Date()
            return signedOut ? .signedOut : .verified
        } catch let failure as KeyTransparency.Failure {
            safetyLog.warning("directory check failed for \(logTags(peer, key)): \(String(describing: failure))")
            return .mismatch
        } catch {
            safetyLog.info("directory check unavailable for \(DebugLog.shared.tag(peer: peer)): \(error)")
            return .unavailable
        }
    }

    /// Before a contact's key is trusted for the first time: false only when
    /// the directory still contradicts it after the publishing delay. Confirmed
    /// and unreachable (offline) both pass; offline is trust on first use.
    func confirmFirstContactKey(peer: String) async -> Bool {
        guard peer != credentials.accountId, peer != Self.relayLocalAccount,
              let key = currentIdentityKey(of: peer)
        else { return true }
        var status = await lookUp(peer: peer, key: key)
        if status == .mismatch || status == .signedOut {
            safetyLog.info("first contact: directory \(String(describing: status)) for \(logTags(peer, key)); checking again in 75 s")
            // A key made in the last minute may not be published yet.
            try? await Task.sleep(for: .seconds(75))
            status = currentIdentityKey(of: peer) == key ? await lookUp(peer: peer, key: key) : .unavailable
        }
        // The relay just gave us this key, so listing none contradicts it.
        if status == .signedOut { status = .mismatch }
        record(status, peer: peer, key: key)
        return status != .mismatch
    }

    /// Keeps the result and, when the directory confirmed the key we use, clears
    /// a pending safety-number-changed warning for it (a new phone or reinstall
    /// whose key everyone is shown the same).
    private func record(_ status: TransparencyStatus, peer: String, key: Data) {
        var changed = keyTransparencyStatus[peer] != status
        if changed {
            let before = keyTransparencyStatus[peer].map { String(describing: $0) } ?? "unchecked"
            safetyLog.info("directory status \(logTags(peer, key)): \(before) -> \(String(describing: status))")
        }
        keyTransparencyStatus[peer] = status
        if status == .verified, currentIdentityKey(of: peer) == key,
           acknowledgeIdentityConfirmedByDirectory(peer: peer, key: key) {
            changed = true
        }
        if changed { refreshConversations() }
    }

    /// Group members not checked in the last few hours, and any whose safety
    /// number changed (the directory may confirm the new key).
    func refreshTransparency(groupMembers members: [String]) async {
        let due = members.filter { member in
            member != credentials.accountId
                && ((keyTransparencyCheckedAt[member].map { Date().timeIntervalSince($0) > 6 * 3600 } ?? true)
                    || hasUnacknowledgedSafetyNumberChange(member))
        }
        for member in due { await refreshTransparency(peer: member) }
    }

    // MARK: What this device accepted before

    private struct SeenState: Codable {
        let version: UInt32
        let chain: Data
    }

    private static func peerStateKey(_ peer: String) -> String { "kt.peer.\(peer)" }
    private static let ownStateKey = "kt.own.state"

    private func seenState(_ key: String) -> SeenState? {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(key)]).first?.first?.data) ?? nil
        else { return nil }
        return try? JSONDecoder().decode(SeenState.self, from: data)
    }

    private func storeSeenState(_ key: String, version: UInt32, chain: Data) {
        guard let data = try? JSONEncoder().encode(SeenState(version: version, chain: chain)) else { return }
        try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)", [.text(key), .blob(data)])
    }

    // MARK: Heads

    private func storedHead() -> KeyTransparency.Head? {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(Self.headKey)]).first?.first?.data) ?? nil
        else { return nil }
        return try? JSONDecoder().decode(KeyTransparency.Head.self, from: data)
    }

    private func store(head: KeyTransparency.Head) {
        guard let data = try? JSONEncoder().encode(head) else { return }
        try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                  [.text(Self.headKey), .blob(data)])
    }

    /// A head is acceptable if it's signed and its log extends (or is extended
    /// by) the last head this device saw. Remembers the newest.
    func acceptHead(_ head: KeyTransparency.Head) async -> Bool {
        guard KeyTransparency.verifySignature(head, signPublicKeys: trustedSignKeys()) else { return false }
        guard let last = storedHead() else {
            store(head: head)
            return true
        }
        if head.logSize == last.logSize { return head.logRoot == last.logRoot }
        let (old, new) = head.logSize > last.logSize ? (last, head) : (head, last)
        guard let proof = try? await apiClient.keyTransparencyConsistency(from: old.logSize, to: new.logSize) else {
            return false
        }
        guard KeyTransparency.verifyConsistency(old: old, new: new, proof: proof) else {
            alarmHistory()
            return false
        }
        if head.logSize > last.logSize { store(head: head) }
        return true
    }

    /// The relay showed a directory whose history doesn't match what it showed
    /// before: tell the user once.
    private func alarmHistory() {
        guard readKVFlag(Self.historyAlarmKey) == false else { return }
        writeKVFlag(Self.historyAlarmKey)
        postRelayNotice("Relay's public record of keys showed this iPhone a history that doesn't match what it showed before or what everyone else sees. Someone may be trying to show you fake keys. Compare safety numbers in person with anyone you need to trust before sharing anything sensitive.")
    }

    // MARK: Signing keys

    private static let endorsementsKey = "kt.endorsements"

    /// The built-in head signing key plus any it endorsed (learned from the
    /// witness's published head, which carries the relay's endorsements).
    func trustedSignKeys() -> [Data] {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(Self.endorsementsKey)]).first?.first?.data) ?? nil,
              let endorsements = try? JSONDecoder().decode([KeyTransparency.Endorsement].self, from: data)
        else { return [KeyTransparency.signPublicKey] }
        return KeyTransparency.trustedSignKeys(endorsements)
    }

    private func storeEndorsements(_ endorsements: [KeyTransparency.Endorsement]) {
        guard !endorsements.isEmpty, let data = try? JSONEncoder().encode(endorsements) else { return }
        try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                  [.text(Self.endorsementsKey), .blob(data)])
    }

    // MARK: Witness

    /// About hourly: the head published outside Relay's servers must be part of
    /// the same history this device was shown. If the relay showed us a
    /// different directory from everyone else, the two can't be reconciled.
    func checkWitnessIfDue() async {
        let now = Int64(Date().timeIntervalSince1970)
        guard now - readKVTimestamp(Self.witnessAtKey) > 3600 else { return }
        // Signed by the relay and co-signed by the witness on another machine.
        guard let (witness, endorsements) = await KeyTransparency.fetchWitnessHead() else { return }
        storeEndorsements(endorsements)
        // A failed consistency check raises the alarm inside acceptHead.
        if await acceptHead(witness) {
            writeKVTimestamp(Self.witnessAtKey, now)
        }
    }

    // MARK: Watching our own account

    /// Every few hours: our account's history holds only keys this device's
    /// account made. The first check takes the history as it is.
    func monitorOwnKeysIfDue() async {
        let now = Int64(Date().timeIntervalSince1970)
        guard now - readKVTimestamp(Self.monitorAtKey) > 3600 else { return }
        guard let own = ownIdentityKey(),
              let (versions, latest) = try? await apiClient.keyTransparencyMonitor(),
              let last = versions.last
        else { return }
        guard await acceptHead(latest.head) else { return }
        let full = KeyTransparency.Lookup(
            vrfProof: latest.vrfProof, version: latest.version, commitment: latest.commitment,
            prevChain: latest.prevChain, nonce: last.nonce, keys: last.keys, proof: latest.proof, head: latest.head)
        guard (try? KeyTransparency.verify(full, account: credentials.accountId, key: own,
                                           signPublicKeys: trustedSignKeys())) != nil,
              let sets = try? KeyTransparency.verifyHistory(versions, latest: full)
        else {
            // Not published yet right after sign-up; checked again next time.
            return
        }
        // Our older history must be exactly what we saw before: the relay
        // can't rewrite it (say, to hide a key it showed someone) unnoticed.
        if let seen = seenState(Self.ownStateKey) {
            var chain = Data(count: 32)
            for v in versions where v.version <= seen.version {
                chain = KeyTransparency.chain(prev: chain, version: v.version, commitment: v.commitment)
            }
            if versions.count < Int(seen.version) || chain != seen.chain {
                alarmHistory()
                return
            }
        }
        storeSeenState(Self.ownStateKey, version: latest.version, chain: KeyTransparency.latestChain(full))
        writeKVTimestamp(Self.monitorAtKey, now)
        var baseline = readKVTimestamp(Self.monitorBaselineKey)
        if baseline == 0 {
            baseline = Int64(latest.version)
            writeKVTimestamp(Self.monitorBaselineKey, baseline)
        }
        for (index, keys) in sets.enumerated() where Int64(index + 1) > baseline {
            if keys.contains(where: { $0 != own }) {
                let alarmKey = "kt.own.alarmed.\(index + 1)"
                guard !readKVFlag(alarmKey) else { continue }
                writeKVFlag(alarmKey)
                postRelayNotice("Relay's public record of keys listed a key for your account that this iPhone didn't make. If you didn't sign in on a new device around then, someone may have been shown a fake key for you. Ask your contacts to compare safety numbers with you.")
            }
        }
    }

    // MARK: kv

    private func readKVTimestamp(_ key: String) -> Int64 {
        guard let data = (try? storage.database.query(
            "SELECT value FROM kv WHERE key = ?", [.text(key)]).first?.first?.data) ?? nil,
              let value = Int64(String(decoding: data, as: UTF8.self))
        else { return 0 }
        return value
    }

    private func writeKVTimestamp(_ key: String, _ value: Int64) {
        try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                  [.text(key), .blob(Data(String(value).utf8))])
    }

    private func readKVFlag(_ key: String) -> Bool { readKVTimestamp(key) != 0 }
    private func writeKVFlag(_ key: String) { writeKVTimestamp(key, 1) }
}
