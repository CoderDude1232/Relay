//
//  OutgoingKind.swift
//  RelayCore
//
//  What a send is, and who it goes to. The kind decides how the relay
//  delivers it (push, queueing) and whether the recipient's safety number
//  must be acknowledged first; callers never set those flags themselves.
//

import Foundation
import RelayKit

/// What is being sent. Each kind implies its `DeliveryPolicy`.
public enum OutgoingKind: Sendable, Equatable {
    /// A chat message, or a change to one (reaction, edit, unsend, poll).
    /// Queued until delivered, and it wakes the recipient.
    case message
    /// State the recipient applies without being told: group changes, sender
    /// keys, profiles, poll votes, live-location moves, screen alerts. Queued
    /// like a message, but no push.
    case quietUpdate
    /// A delivery or read receipt: best effort, never pushed, and allowed while
    /// a safety-number change is pending (it carries nothing).
    case receipt
    /// A typing indicator: live only, never stored by the relay.
    case typing
    /// A call signal. Live control traffic (answer, ICE...) isn't stored; only
    /// a hang-up or a call-link join request puts up a banner.
    case callSignal(Relay_Content_CallMessage.TypeEnum)

    /// How the relay handles a send of this kind to `recipient`. A copy for our
    /// own devices is never pushed and needs no acknowledgement.
    public func policy(for recipient: OutboxRecipient) -> DeliveryPolicy {
        if case .ownDevices = recipient { return .ownDeviceSync }
        switch self {
        case .message:
            return DeliveryPolicy(ephemeral: false, silent: false, noPush: false)
        case .quietUpdate:
            return DeliveryPolicy(ephemeral: false, silent: false, noPush: true)
        case .receipt:
            return DeliveryPolicy(ephemeral: false, silent: true, noPush: false)
        case .typing:
            return DeliveryPolicy(ephemeral: true, silent: false, noPush: false)
        case .callSignal(let type):
            return DeliveryPolicy(ephemeral: Self.isEphemeralCallSignal(type), silent: false,
                                  noPush: !Self.callSignalWakes(type))
        }
    }

    /// OFFER and HANGUP must survive offline delivery; ANSWER/ICE/BUSY/RINGING
    /// are live control traffic.
    static func isEphemeralCallSignal(_ type: Relay_Content_CallMessage.TypeEnum) -> Bool {
        switch type {
        case .answer, .ice, .busy, .ringing, .groupJoin, .groupLeave, .linkRoster:
            return true
        // A join request must wake the host; admit/deny must reach a joiner
        // whose app was briefly backgrounded.
        case .offer, .hangup, .groupRing, .linkJoinRequest, .linkAdmit, .linkDeny, .UNRECOGNIZED:
            return false
        }
    }

    /// Only a hang-up (missed call) and a call-link join request put up a
    /// banner. An offer or group ring rings through VoIP push instead, and a
    /// normal push for it would show an empty "New message".
    static func callSignalWakes(_ type: Relay_Content_CallMessage.TypeEnum) -> Bool {
        switch type {
        case .hangup, .linkJoinRequest, .UNRECOGNIZED: true
        default: false
        }
    }
}

/// The relay flags for one send. Derived from `OutgoingKind`; never built by
/// callers.
public struct DeliveryPolicy: Sendable, Equatable {
    /// Live only: the relay doesn't store it for an offline device.
    public let ephemeral: Bool
    /// Best effort: no push and no reliable queueing.
    public let silent: Bool
    /// Queued as usual, but no push.
    public let noPush: Bool

    /// Receipts and typing carry nothing, so they may go out while a
    /// safety-number change is waiting for the user.
    public var checksIdentity: Bool { !ephemeral && !silent }

    static let ownDeviceSync = DeliveryPolicy(ephemeral: false, silent: false, noPush: true)
}

/// Who a send goes to.
public enum OutboxRecipient: Sendable, Equatable {
    /// Every device of one account.
    case peer(String)
    /// Each account separately, best effort: one failing doesn't stop the
    /// rest, and failures are logged rather than thrown.
    case members([String])
    /// A group message: encrypted once with our sender key and fanned out to
    /// every member but us. A message id makes it resumable (members already
    /// reached are skipped on retry).
    case group(OutboxGroup)
    /// A chat: each other participant (best effort, like `.members`), then a
    /// copy to our other devices unless the kind is live-only (typing).
    case conversation(OutboxConversation)
    /// Our other devices, as a sync copy of something sent to `syncRecipient`
    /// (a peer account or group id; empty for account-wide state).
    case ownDevices(syncRecipient: String)
}

public struct OutboxGroup: Sendable, Equatable {
    public let id: String
    public let members: [String]
    public let distributionId: String

    public init(id: String, members: [String], distributionId: String) {
        self.id = id
        self.members = members
        self.distributionId = distributionId
    }
}

/// Who a chat's control messages (reactions, edits, unsends, typing) reach.
public struct OutboxConversation: Sendable, Equatable {
    /// Everyone but us.
    public let members: [String]
    /// The peer account or group id our other devices file the copy under.
    public let syncRecipient: String
    /// Set on the content for a group chat.
    public let groupId: String?

    public init(members: [String], syncRecipient: String, groupId: String?) {
        self.members = members
        self.syncRecipient = syncRecipient
        self.groupId = groupId
    }
}

/// One device of an account, as the bundle fetch reported it. Stored in kv
/// `peer-devices:<account>`; the JSON shape must stay the same.
public struct OutboxDevice: Codable, Sendable, Equatable {
    public let id: UInt32
    public let mailboxId: String?
    public let registrationId: UInt32

    public init(id: UInt32, mailboxId: String?, registrationId: UInt32) {
        self.id = id
        self.mailboxId = mailboxId
        self.registrationId = registrationId
    }
}

/// One device of one account, for encryption.
public struct DeviceAddress: Sendable, Hashable {
    public let account: String
    public let deviceId: UInt32

    public init(account: String, deviceId: UInt32) {
        self.account = account
        self.deviceId = deviceId
    }
}

public enum OutboxError: LocalizedError, Equatable {
    /// We have no sealed-sender access key for them, so a send would name us
    /// to the relay. Sending fails closed.
    case recipientCannotReceivePrivately

    public var errorDescription: String? {
        switch self {
        case .recipientCannotReceivePrivately:
            return "This contact's app can't receive sealed messages, so it wasn't sent. Ask them to update Relay."
        }
    }
}
