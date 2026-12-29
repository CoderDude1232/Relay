//
//  NearbyRadio.swift
//  RelayKit
//
//  What Bluetooth messaging needs from a radio. The app's is Core Bluetooth
//  (Relay/Nearby/BluetoothRadio.swift); tests use one in memory, and another
//  (Wi-Fi Aware, say) could take its place without touching the rest.
//

import Foundation

public enum NearbyAvailability: Sendable, Equatable {
    /// Not started, or iOS hasn't said yet.
    case unknown
    case ready
    /// Bluetooth is switched off.
    case off
    /// The user said no to iOS's Bluetooth question.
    case denied
    case unsupported
}

/// An ordered, reliable stream of bytes to one nearby phone.
@MainActor
public protocol NearbyChannel: AnyObject {
    /// True on the phone that made the connection.
    var isInitiator: Bool { get }
    /// The radio's own name for the other phone, if it has one. Changes every
    /// so often and says nothing about who it is; only used to not call the
    /// same phone straight back.
    var peripheralId: UUID? { get }
    /// Bytes accepted by `write` and not yet handed to the radio.
    var queuedBytes: Int { get }
    var onReceive: ((Data) -> Void)? { get set }
    var onDrained: (() -> Void)? { get set }
    var onClose: (() -> Void)? { get set }
    func write(_ data: Data)
    func close()
}

@MainActor
public protocol NearbyRadio: AnyObject {
    var availability: NearbyAvailability { get }
    var onAvailabilityChange: (() -> Void)? { get set }
    var onChannel: ((any NearbyChannel) -> Void)? { get set }
    /// Asked before connecting to a phone the scan found.
    var shouldConnect: ((UUID) -> Bool)? { get set }
    func setAdvertising(_ on: Bool)
    func setScanning(_ on: Bool)
    /// Stops everything and drops every channel.
    func stop()
}
