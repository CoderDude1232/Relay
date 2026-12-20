//
//  ProfileSync.swift
//  Relay
//
//  Profiles contacts fetch for themselves (content.proto EncryptedProfile,
//  server README "Encrypted profiles"). Our name, photo, bio and links are
//  kept on the relay as one fixed-size blob, encrypted under a profile key
//  only our contacts hold (it travels in our ProfileUpdate), at an id derived
//  from that key, so the relay can't tell whose profile it is. Contacts fetch
//  it whenever they like: after connecting, when a chat opens and straight
//  after a restore, so a photo is never stuck at whatever was last pushed.
//
//  Contacts can only read: the write secret is random, kept with the profile
//  key in the chat list but never sent to contacts, and every profile is
//  signed with our identity key, which contacts check. (Version 1 derived the
//  write secret from the shared key, so any contact could replace or delete
//  the profile; the first v2 run moves to a new key and deletes the old copy.)
//
//  The profile key goes with the chat list (AccountStorage.swift), so all our
//  devices share it and a restored device keeps contacts' keys. Blocking
//  someone changes it, and everyone else is sent the new one.
//

import CryptoKit
import Foundation
import LibSignalClient
import OSLog
import RelayKit
import SecureStorage
import SwiftProtobuf
import UIKit

private let profileLog = Logger(subsystem: "app.relaymsg", category: "profiles")

extension MessagingService {
    static let myProfileKeyKV = "me:profileKey"
    /// When the key was made or adopted (ms), so the newest wins across devices.
    static let myProfileKeyAtKV = "me:profileKeyAt"
    /// The write secret for our current key; never leaves our own devices.
    static let myProfileWriteKV = "me:profileWrite"
    private static let myProfileUploadedKV = "me:profileUploaded"   // "<rev>|<key tag>"
    private static let myProfileUploadedAtKV = "me:profileUploadedAt"
    private static let profileSyncAtKV = "me:profileSyncAt"
    static let blobSize = 64 << 10

    /// What a profile key opens: where the profile is and how it's encrypted.
    /// Anyone holding the key can read; writing needs the separate secret.
    struct ProfileKeys {
        let id: Data
        let enc: SymmetricKey

        init(_ key: Data) {
            func derive(_ label: String) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), info: Data(label.utf8), outputByteCount: 32)
            }
            id = derive("relay-profile-v2-id").withUnsafeBytes { Data($0) }
            enc = derive("relay-profile-v2-enc")
        }

        /// Where a version-1 profile was and its write secret, to delete it.
        static func legacy(_ key: Data) -> (id: Data, write: Data) {
            func derive(_ label: String) -> Data {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), info: Data(label.utf8), outputByteCount: 32)
                    .withUnsafeBytes { Data($0) }
            }
            return (derive("relay-profile-v1-id"), derive("relay-profile-v1-write"))
        }
    }

    private static func randomSecret() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    // MARK: - Keys

    private func profileKV(_ key: String) -> Data? {
        (try? storage.database.query("SELECT value FROM kv WHERE key = ?", [.text(key)]).first?.first?.data) ?? nil
    }

    private func setProfileKV(_ key: String, _ value: Data?) {
        if let value {
            try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)", [.text(key), .blob(value)])
        } else {
            try? storage.database.run("DELETE FROM kv WHERE key = ?", [.text(key)])
        }
    }

    /// Our profile key, made (with its write secret) on first use.
    var myProfileKey: Data {
        if let key = profileKV(Self.myProfileKeyKV), key.count == 32 { return key }
        let key = Self.randomSecret()
        setProfileKV(Self.myProfileKeyKV, key)
        setProfileKV(Self.myProfileWriteKV, Self.randomSecret())
        writeKVInt(Self.myProfileKeyAtKV, Int64(Date().timeIntervalSince1970 * 1000))
        return key
    }

    /// The write secret for `myProfileKey`; nil until a key from version 1
    /// has been replaced.
    var myProfileWrite: Data? {
        profileKV(Self.myProfileWriteKV).flatMap { $0.count == 32 ? $0 : nil }
    }

    /// Takes the profile key another of our devices uses, if it's newer than
    /// ours (from the chat list). Only with its write secret: a key without
    /// one comes from a version-1 device, and this device would lose the
    /// ability to update its own profile.
    func adoptMyProfileKey(_ key: Data, write: Data?, madeAt: Int64) {
        guard key.count == 32, let write, write.count == 32,
              key != profileKV(Self.myProfileKeyKV) || myProfileWrite == nil,
              madeAt > readKVInt(Self.myProfileKeyAtKV) || myProfileWrite == nil
        else { return }
        setProfileKV(Self.myProfileKeyKV, key)
        setProfileKV(Self.myProfileWriteKV, write)
        writeKVInt(Self.myProfileKeyAtKV, madeAt)
        Task {
            await uploadMyProfile()
            distributeProfileUpdate()
        }
    }

    static func peerProfileKeyKV(_ account: String) -> String { "ppk:\(account)" }
    private static func peerProfileETagKV(_ account: String) -> String { "ppe:\(account)" }
    private static func peerProfileFetchedKV(_ account: String) -> String { "ppf:\(account)" }

    func peerProfileKey(_ account: String) -> Data? {
        profileKV(Self.peerProfileKeyKV(account)).flatMap { $0.count == 32 ? $0 : nil }
    }

    /// Keeps a contact's profile key; a new one is fetched with straight away.
    func rememberPeerProfileKey(_ key: Data, for account: String) {
        guard key.count == 32, key != peerProfileKey(account) else { return }
        setProfileKV(Self.peerProfileKeyKV(account), key)
        setProfileKV(Self.peerProfileETagKV(account), nil)
        scheduleAccountStorageUploadIfChanged()
        Task { await refreshPeerProfile(account, maxAge: 0) }
    }

    /// Every contact's profile key, for the chat list.
    func peerProfileKeys() -> [String: Data] {
        let rows = (try? storage.database.query("SELECT key, value FROM kv WHERE key LIKE 'ppk:%'")) ?? []
        var keys: [String: Data] = [:]
        for row in rows {
            guard let name = row.first?.string, let value = row.count > 1 ? row[1].data : nil, value.count == 32 else { continue }
            keys[String(name.dropFirst(4))] = value
        }
        return keys
    }

    // MARK: - Our profile

    /// Uploads our profile when it or the key changed, and weekly regardless so
    /// the relay keeps it.
    func uploadMyProfile(force: Bool = false) async {
        guard !isDemoAccount else { return }
        let key = myProfileKey
        guard let write = myProfileWrite else {
            // A version-1 key: contacts hold its write secret. Replace it.
            await rotateMyProfileKey()
            return
        }
        let marker = Data("\(max(myProfileRevision, 1))|\(Self.keyTag(key))".utf8)
        let age = Int64(Date().timeIntervalSince1970) - readKVInt(Self.myProfileUploadedAtKV)
        guard force || profileKV(Self.myProfileUploadedKV) != marker || age > 7 * 86400 else { return }
        var profile = Relay_Content_EncryptedProfile()
        profile.displayName = myDisplayName ?? ""
        profile.timestamp = max(myProfileRevision, 1)
        profile.status = myStatus
        profile.bio = myBio
        profile.phone = myProfilePhone
        profile.email = myProfileEmail
        profile.links = myLinks.map {
            var l = Relay_Content_ProfileLink()
            l.label = $0.label
            l.url = $0.url
            return l
        }
        let keys = ProfileKeys(key)
        do {
            let identity = try ownIdentityKeyPair()
            // readMyAvatar throws on a failed read: no upload without a photo we have.
            let blob = try Self.sealProfile(profile, avatar: try readMyAvatar(), keys: keys, identity: identity)
            try await apiClient.putProfile(id: keys.id, writeSecret: write, blob: blob)
            setProfileKV(Self.myProfileUploadedKV, marker)
            writeKVInt(Self.myProfileUploadedAtKV, Int64(Date().timeIntervalSince1970))
        } catch RelayAPIError.http(status: 403, _) where !rotatingAfterRefusal {
            // Someone else holds this id (another of our devices that made the
            // same key with a different secret, or a contact who got in first).
            // A fresh key nobody has seen fixes it.
            profileLog.error("profile id held under another write secret; changing key")
            rotatingAfterRefusal = true
            await rotateMyProfileKey()
            rotatingAfterRefusal = false
        } catch {
            profileLog.error("profile upload failed: \(PrivacyRedactor.error(error), privacy: .public)")
        }
    }

    /// After blocking someone (or to leave a version-1 key): a new key and
    /// write secret, the profile uploaded under them before anyone learns the
    /// key, the old copy deleted, and the new key sent to everyone else
    /// (distributeProfileUpdate skips the blocked).
    func rotateMyProfileKey() async {
        let oldKey = myProfileKey
        let oldWrite = myProfileWrite
        setProfileKV(Self.myProfileKeyKV, Self.randomSecret())
        setProfileKV(Self.myProfileWriteKV, Self.randomSecret())
        writeKVInt(Self.myProfileKeyAtKV, Int64(Date().timeIntervalSince1970 * 1000))
        scheduleAccountStorageUploadIfChanged()
        await uploadMyProfile(force: true)
        if let oldWrite {
            try? await apiClient.deleteProfile(id: ProfileKeys(oldKey).id, writeSecret: oldWrite)
        } else {
            let legacy = ProfileKeys.legacy(oldKey)
            try? await apiClient.deleteProfile(id: legacy.id, writeSecret: legacy.write)
        }
        distributeProfileUpdate()
    }

    // MARK: - Contacts' profiles

    /// Fetches a contact's profile unless it was checked within `maxAge`
    /// seconds. Unchanged profiles aren't downloaded again.
    func refreshPeerProfile(_ account: String, maxAge: TimeInterval) async {
        guard let key = peerProfileKey(account), !isBlocked(account) else { return }
        let now = Int64(Date().timeIntervalSince1970)
        guard now - readKVInt(Self.peerProfileFetchedKV(account)) >= Int64(maxAge) else { return }
        writeKVInt(Self.peerProfileFetchedKV(account), now)
        let keys = ProfileKeys(key)
        let etag = profileKV(Self.peerProfileETagKV(account)).flatMap { String(data: $0, encoding: .utf8) }
        do {
            switch try await apiClient.fetchProfile(id: keys.id, etag: etag) {
            case .unchanged, .missing:
                return
            case .changed(let blob, let newETag):
                guard let profile = Self.openProfile(blob, keys: keys, signers: peerIdentityKeys(account)) else {
                    profileLog.error("a contact's profile didn't decrypt or wasn't signed by them")
                    return
                }
                await applyFetchedProfile(profile, account: account)
                profileLog.info("fetched a contact's profile (photo: \(!profile.avatarJpeg.isEmpty, privacy: .public))")
                setProfileKV(Self.peerProfileETagKV(account), newETag.map { Data($0.utf8) })
            }
        } catch {
            // Tried again next time.
            writeKVInt(Self.peerProfileFetchedKV(account), 0)
        }
    }

    /// Every contact whose key we have, a few at a time.
    func refreshPeerProfiles(maxAge: TimeInterval) async {
        let accounts = Array(peerProfileKeys().keys)
        await withTaskGroup(of: Void.self) { group in
            var next = accounts.makeIterator()
            for _ in 0..<4 {
                guard let account = next.next() else { break }
                group.addTask { await self.refreshPeerProfile(account, maxAge: maxAge) }
            }
            while await group.next() != nil {
                if let account = next.next() {
                    group.addTask { await self.refreshPeerProfile(account, maxAge: maxAge) }
                }
            }
        }
    }

    /// On connecting: our profile up to date on the relay, and contacts'
    /// checked at most every 6 hours.
    func syncProfilesAfterConnecting() async {
        let now = Int64(Date().timeIntervalSince1970)
        guard now - readKVInt(Self.profileSyncAtKV) >= 15 * 60 else { return }
        writeKVInt(Self.profileSyncAtKV, now)
        await uploadMyProfile()
        // Contacts who don't have our current key yet (first run of this
        // build, or a key changed elsewhere) get it now, once.
        distributeProfileUpdate()
        await refreshPeerProfiles(maxAge: Self.profileRefreshInterval)
        startProfileRefreshLoop()
    }

    /// How often contacts' profiles are checked while the app is open. An
    /// unchanged profile costs one small "not modified" answer.
    static let profileRefreshInterval: TimeInterval = 3600

    /// Re-checks every contact's profile hourly while the app runs, so a
    /// photo missed at a restore or a push arrives anyway.
    private func startProfileRefreshLoop() {
        guard profileRefreshTask == nil else { return }
        profileRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.profileRefreshInterval))
                guard let self, !Task.isCancelled else { return }
                await self.refreshPeerProfiles(maxAge: Self.profileRefreshInterval - 60)
            }
        }
    }

    // MARK: - Encryption

    static func keyTag(_ key: Data) -> Int64 {
        Int64(bitPattern: SHA256.hash(data: key).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
    }

    /// Every identity key we hold for `account`'s devices (one, normally: an
    /// account's devices share it).
    private func peerIdentityKeys(_ account: String) -> [IdentityKey] {
        let rows = (try? storage.database.query(
            "SELECT identity_key FROM remote_identities WHERE address = ?", [.text(account)])) ?? []
        return rows.compactMap { $0.first?.data }.compactMap { try? IdentityKey(bytes: $0) }
    }

    static let profileSignatureSize = 64

    /// What the identity key signs: the profile's id and its serialized body.
    private static func profileSignedBytes(id: Data, body: Data) -> Data {
        Data("relay-profile-v2|".utf8) + id + body
    }

    /// Largest serialized profile: the blob less nonce, tag, length and
    /// signature.
    private static let maxProfileBytes = blobSize - 12 - 16 - 4 - profileSignatureSize

    /// Pads, signs and encrypts `profile` with our photo, re-encoding the
    /// photo smaller until it fits. Plaintext: length ‖ body ‖ signature ‖ zeros.
    static func sealProfile(
        _ profile: Relay_Content_EncryptedProfile, avatar: Data?, keys: ProfileKeys, identity: IdentityKeyPair
    ) throws -> Data {
        var profile = profile
        var body = try profile.serializedData()
        if let avatar {
            for size in [512, 384, 256, 192, 128] {
                profile.avatarJpeg = size == 512 ? avatar : (SafeImage.avatarJPEG(from: avatar, maxPixelSize: size) ?? Data())
                body = try profile.serializedData()
                if body.count <= maxProfileBytes { break }
            }
        }
        if body.count > maxProfileBytes {
            profile.avatarJpeg = Data()
            body = try profile.serializedData()
        }
        guard body.count <= maxProfileBytes else { throw RelayAPIError.malformedResponse }
        let signature = Data(identity.privateKey.generateSignature(message: profileSignedBytes(id: keys.id, body: body)))
        guard signature.count == profileSignatureSize else { throw RelayAPIError.malformedResponse }
        var plaintext = Data()
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { plaintext.append(contentsOf: $0) }
        plaintext.append(body)
        plaintext.append(signature)
        plaintext.append(Data(count: blobSize - 12 - 16 - plaintext.count))
        guard let sealed = try AES.GCM.seal(plaintext, using: keys.enc, authenticating: keys.id).combined else {
            throw RelayAPIError.malformedResponse
        }
        return sealed
    }

    /// Decrypts a profile and checks it was signed by one of `signers`.
    static func openProfile(
        _ blob: Data, keys: ProfileKeys, signers: [IdentityKey]
    ) -> Relay_Content_EncryptedProfile? {
        guard blob.count == blobSize, !signers.isEmpty,
              let box = try? AES.GCM.SealedBox(combined: blob),
              let opened = try? AES.GCM.open(box, using: keys.enc, authenticating: keys.id),
              opened.count >= 4
        else { return nil }
        let plaintext = Data(opened)
        let length = Int(plaintext.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        guard length <= plaintext.count - 4 - profileSignatureSize else { return nil }
        let body = plaintext.subdata(in: 4..<(4 + length))
        let signature = plaintext.subdata(in: (4 + length)..<(4 + length + profileSignatureSize))
        let signed = profileSignedBytes(id: keys.id, body: body)
        guard signers.contains(where: { (try? $0.publicKey.verifySignature(message: signed, signature: signature)) == true })
        else { return nil }
        return try? Relay_Content_EncryptedProfile(serializedBytes: body)
    }
}

extension MessagingService {
    /// From the chat list: our key if another device's is newer, and any
    /// contact's key we don't have yet (one received since stays). Contacts'
    /// profiles are then fetched, which is what brings photos back after a
    /// restore.
    func importProfileKeys(from snapshot: BackupSnapshot) {
        if let key = snapshot.myProfileKey {
            adoptMyProfileKey(key, write: snapshot.myProfileWrite, madeAt: snapshot.myProfileKeyAt ?? 0)
        }
        var added = false
        for (account, key) in snapshot.profileKeys ?? [:] where key.count == 32 && account != credentials.accountId {
            guard peerProfileKey(account) == nil else { continue }
            try? storage.database.run("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                                      [.text(Self.peerProfileKeyKV(account)), .blob(key)])
            added = true
        }
        if added { Task { await refreshPeerProfiles(maxAge: 0) } }
    }
}
