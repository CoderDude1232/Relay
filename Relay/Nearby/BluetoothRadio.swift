//
//  BluetoothRadio.swift
//  Relay
//
//  The nearby radio over Core Bluetooth. A phone with no signal advertises one
//  fixed service and a random token (NearbyMeeting); a phone that finds it
//  connects and subscribes. Bytes go one way as writes and the other as
//  notifications. Who the phones are, and all encryption, is NearbyLink's
//  business (RelayKit).
//

import CoreBluetooth
import Foundation
import RelayKit
import SecureStorage

private let serviceId = CBUUID(string: "AC8C92D6-DC4A-4490-B3B6-20C514F787B0")
/// Written by the phone that connected.
private let inboxId = CBUUID(string: "2AED8730-9293-4EDA-B193-9799EDB78C6F")
/// Notifies the phone that connected.
private let outboxId = CBUUID(string: "7BD24D4B-1665-4F27-925A-6136C40B0363")

final class BluetoothRadio: NSObject, NearbyRadio {
    /// iOS has asked about Bluetooth already, whatever the answer was. Making
    /// a manager before then would make it ask with no explanation.
    static var hasBeenAsked: Bool { CBManager.authorization != .notDetermined }

    var onAvailabilityChange: (() -> Void)?
    var onChannel: ((any NearbyChannel) -> Void)?
    var shouldConnect: ((UUID) -> Bool)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheralManager?
    private var wantsAdvertising = false
    private var wantsScanning = false
    private var isServiceAdded = false
    private var outbox: CBMutableCharacteristic?

    /// Phones being connected to, before their channel is open.
    private var connecting: [UUID: CBPeripheral] = [:]
    private var outgoing: [UUID: CentralChannel] = [:]
    private var incoming: [UUID: PeripheralChannel] = [:]

    /// The tokens of phones we're connected or connecting to. iOS gives a
    /// phone a new id every so often; the token stays.
    private var tokens: [UUID: String] = [:]
    private var meeting = NearbyMeeting()
    private var hasLoggedSighting: Set<UUID> = []
    private let log = RelayLog("bluetooth")

    private static let connectTimeout: Duration = .seconds(12)
    private static let maxConnecting = 2

    /// Makes the managers. iOS asks for permission here the first time.
    func activate() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        peripheral = CBPeripheralManager(delegate: self, queue: .main, options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
    }

    var availability: NearbyAvailability {
        switch CBManager.authorization {
        case .denied, .restricted: return .denied
        case .notDetermined: return .unknown
        default: break
        }
        switch central?.state {
        case .poweredOn: return .ready
        case .poweredOff: return .off
        case .unauthorized: return .denied
        case .unsupported: return .unsupported
        default: return .unknown
        }
    }

    func setAdvertising(_ on: Bool) {
        guard on != wantsAdvertising else { return }
        wantsAdvertising = on
        log.info("advertising wanted: \(on)")
        updateAdvertising()
    }

    func setScanning(_ on: Bool) {
        guard on != wantsScanning else { return }
        wantsScanning = on
        updateScanning()
    }

    func stop() {
        setAdvertising(false)
        setScanning(false)
        for channel in outgoing.values { channel.close() }
        for channel in incoming.values { channel.close() }
        for phone in connecting.values { central?.cancelPeripheralConnection(phone) }
        connecting = [:]
        tokens = [:]
        hasLoggedSighting = []
        meeting.startOver()
    }

    private func updateAdvertising() {
        guard let peripheral, peripheral.state == .poweredOn else { return }
        guard wantsAdvertising else {
            if peripheral.isAdvertising { peripheral.stopAdvertising() }
            return
        }
        if !isServiceAdded {
            isServiceAdded = true
            let inbox = CBMutableCharacteristic(type: inboxId, properties: .writeWithoutResponse, value: nil, permissions: .writeable)
            let outbox = CBMutableCharacteristic(type: outboxId, properties: .notify, value: nil, permissions: .readable)
            self.outbox = outbox
            let service = CBMutableService(type: serviceId, primary: true)
            service.characteristics = [inbox, outbox]
            peripheral.add(service) // advertises once it's added
        } else if !peripheral.isAdvertising {
            peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceId],
                                         CBAdvertisementDataLocalNameKey: meeting.token])
        }
    }

    private func updateScanning() {
        guard let central, central.state == .poweredOn else { return }
        if wantsScanning {
            // Duplicates, so a phone passed over once is offered again.
            central.scanForPeripherals(withServices: [serviceId], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else if central.isScanning {
            central.stopScan()
        }
    }

    private func dropAll() {
        connecting = [:]
        tokens = [:]
        let gone: [any Droppable] = Array(outgoing.values) + Array(incoming.values)
        outgoing = [:]
        incoming = [:]
        for channel in gone { channel.dropped() }
    }

    private func giveUp(on phone: CBPeripheral, _ why: String) {
        log.warning("gave up connecting: \(why)")
        connecting[phone.identifier] = nil
        outgoing.removeValue(forKey: phone.identifier)?.dropped()
        tokens[phone.identifier] = nil
        central?.cancelPeripheralConnection(phone)
    }
}

/// A channel the radio can end because the other phone went away.
private protocol Droppable {
    func dropped()
}

// MARK: - Connecting to a phone

extension BluetoothRadio: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log.info("central state \(central.state.rawValue), permission \(CBManager.authorization.rawValue)")
        if central.state == .poweredOn { updateScanning() } else { dropAll() }
        onAvailabilityChange?()
    }

    func centralManager(_ central: CBCentralManager, didDiscover phone: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let id = phone.identifier
        let token = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        if hasLoggedSighting.insert(id).inserted {
            log.info("found a phone, signal \(rssi.intValue), token \(token == nil ? "missing" : "present")")
        }
        guard wantsScanning, connecting[id] == nil, outgoing[id] == nil, connecting.count < Self.maxConnecting,
              token == nil || !tokens.values.contains(token!),
              meeting.shouldConnect(to: id, token: token, isAdvertising: wantsAdvertising, hasIncoming: !incoming.isEmpty),
              shouldConnect?(id) == true else { return }
        log.info("connecting")
        connecting[id] = phone
        tokens[id] = token
        phone.delegate = self
        central.connect(phone)
        Task { [weak self] in
            // Core Bluetooth never gives up by itself.
            try? await Task.sleep(for: Self.connectTimeout)
            guard let self, self.connecting[id] === phone else { return }
            self.giveUp(on: phone, "timed out, state \(phone.state.rawValue), services \(phone.services?.count ?? -1)")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect phone: CBPeripheral) {
        guard connecting[phone.identifier] != nil else { return central.cancelPeripheralConnection(phone) }
        log.info("connected, looking for the service")
        phone.discoverServices([serviceId])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect phone: CBPeripheral, error: Error?) {
        log.warning("couldn't connect: \(Self.code(error))")
        connecting[phone.identifier] = nil
        tokens[phone.identifier] = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral phone: CBPeripheral, error: Error?) {
        log.info("disconnected: \(Self.code(error))")
        connecting[phone.identifier] = nil
        tokens[phone.identifier] = nil
        outgoing.removeValue(forKey: phone.identifier)?.dropped()
    }

    /// Core Bluetooth's error, without its text.
    private static func code(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "no error" }
        return "\(error.domain) \(error.code)"
    }

    func peripheral(_ phone: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = phone.services?.first(where: { $0.uuid == serviceId }) else {
            return giveUp(on: phone, "service not found, \(Self.code(error))")
        }
        phone.discoverCharacteristics([inboxId, outboxId], for: service)
    }

    func peripheral(_ phone: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard connecting[phone.identifier] != nil,
              let inbox = service.characteristics?.first(where: { $0.uuid == inboxId }),
              let outbox = service.characteristics?.first(where: { $0.uuid == outboxId })
        else { return giveUp(on: phone, "characteristics not found, \(Self.code(error))") }
        // Made before subscribing: their first bytes can come before iOS says
        // the subscription is on.
        outgoing[phone.identifier] = CentralChannel(phone: phone, inbox: inbox) { [weak self] channel in
            guard let self else { return }
            if self.outgoing[phone.identifier] === channel { self.outgoing[phone.identifier] = nil }
            self.central?.cancelPeripheralConnection(phone)
        }
        phone.setNotifyValue(true, for: outbox)
    }

    func peripheral(_ phone: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard connecting.removeValue(forKey: phone.identifier) != nil, let channel = outgoing[phone.identifier] else { return }
        guard error == nil, characteristic.isNotifying else {
            return giveUp(on: phone, "couldn't subscribe, \(Self.code(error))")
        }
        log.info("subscribed")
        if let onChannel { onChannel(channel) } else { channel.close() }
    }

    func peripheral(_ phone: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.uuid == outboxId, let data = characteristic.value else { return }
        outgoing[phone.identifier]?.receive(data)
    }

    func peripheralIsReady(toSendWriteWithoutResponse phone: CBPeripheral) {
        outgoing[phone.identifier]?.pump()
    }

    func peripheral(_ phone: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard invalidatedServices.contains(where: { $0.uuid == serviceId }) else { return }
        central?.cancelPeripheralConnection(phone)
    }
}

// MARK: - Being connected to

extension BluetoothRadio: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        log.info("peripheral state \(peripheral.state.rawValue)")
        if peripheral.state == .poweredOn {
            updateAdvertising()
        } else {
            // iOS forgets the service when Bluetooth goes off.
            isServiceAdded = false
            outbox = nil
            peripheral.removeAllServices()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if error != nil {
            log.warning("couldn't add the service: \(Self.code(error))")
            isServiceAdded = false
        } else {
            updateAdvertising()
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        log.info("advertising started: \(Self.code(error))")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == outboxId, let outbox else { return }
        log.info("a phone subscribed to us")
        // For quicker texts; the link is short-lived.
        peripheral.setDesiredConnectionLatency(.low, for: central)
        let channel = PeripheralChannel(manager: peripheral, central: central, outbox: outbox) { [weak self] channel in
            if self?.incoming[central.identifier] === channel { self?.incoming[central.identifier] = nil }
        }
        incoming.removeValue(forKey: central.identifier)?.dropped()
        incoming[central.identifier] = channel
        if let onChannel { onChannel(channel) } else { channel.close() }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        incoming.removeValue(forKey: central.identifier)?.dropped()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests where request.characteristic.uuid == inboxId {
            if let data = request.value { incoming[request.central.identifier]?.receive(data) }
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        for channel in incoming.values { channel.pump() }
    }
}

// MARK: - Channels

/// What both kinds of channel share: a queue out, and holding on to bytes that
/// come in before anyone is listening.
private class BluetoothChannel: NearbyChannel, Droppable {
    let isInitiator: Bool
    let peripheralId: UUID?
    var onReceive: ((Data) -> Void)? {
        didSet {
            guard onReceive != nil, !early.isEmpty else { return }
            let data = early
            early = Data()
            onReceive?(data)
        }
    }
    var onDrained: (() -> Void)?
    var onClose: (() -> Void)?
    private var early = Data()
    fileprivate var queue = Data()
    fileprivate var isOpen = true
    private var isPumping = false

    var queuedBytes: Int { queue.count }

    init(isInitiator: Bool, peripheralId: UUID?) {
        self.isInitiator = isInitiator
        self.peripheralId = peripheralId
    }

    /// Hands over the next piece; false if the radio is full for now.
    fileprivate func sendPiece() -> Bool { false }
    fileprivate func finish() {}

    func write(_ data: Data) {
        guard isOpen else { return }
        queue.append(data)
        pump()
    }

    fileprivate func pump() {
        guard isOpen, !isPumping else { return }
        isPumping = true
        var sent = false
        while isOpen, !queue.isEmpty, sendPiece() { sent = true }
        isPumping = false
        if sent, isOpen { onDrained?() }
    }

    fileprivate func receive(_ data: Data) {
        guard isOpen, !data.isEmpty else { return }
        if let onReceive {
            onReceive(data)
        } else if early.count < 4096 {
            early.append(data)
        }
    }

    func close() {
        guard isOpen else { return }
        finish()
        isOpen = false
        queue = Data()
    }

    func dropped() {
        guard isOpen else { return }
        isOpen = false
        queue = Data()
        onClose?()
    }
}

/// To a phone this one connected to.
private final class CentralChannel: BluetoothChannel {
    private let phone: CBPeripheral
    private let inbox: CBCharacteristic
    private let onFinish: (CentralChannel) -> Void
    private var hasWritten = false

    init(phone: CBPeripheral, inbox: CBCharacteristic, onFinish: @escaping (CentralChannel) -> Void) {
        self.phone = phone
        self.inbox = inbox
        self.onFinish = onFinish
        super.init(isInitiator: true, peripheralId: phone.identifier)
    }

    override fileprivate func sendPiece() -> Bool {
        // iOS can say "not ready" until the first write has been made.
        guard phone.state == .connected, phone.canSendWriteWithoutResponse || !hasWritten else { return false }
        hasWritten = true
        let size = max(20, phone.maximumWriteValueLength(for: .withoutResponse))
        phone.writeValue(Data(queue.prefix(size)), for: inbox, type: .withoutResponse)
        queue = Data(queue.dropFirst(size))
        return true
    }

    override fileprivate func finish() { onFinish(self) }
}

/// To a phone that connected to this one.
private final class PeripheralChannel: BluetoothChannel {
    private let manager: CBPeripheralManager
    private let central: CBCentral
    private let outbox: CBMutableCharacteristic
    private let onFinish: (PeripheralChannel) -> Void

    init(manager: CBPeripheralManager, central: CBCentral, outbox: CBMutableCharacteristic, onFinish: @escaping (PeripheralChannel) -> Void) {
        self.manager = manager
        self.central = central
        self.outbox = outbox
        self.onFinish = onFinish
        super.init(isInitiator: false, peripheralId: nil)
    }

    override fileprivate func sendPiece() -> Bool {
        let size = max(20, central.maximumUpdateValueLength)
        guard manager.updateValue(Data(queue.prefix(size)), for: outbox, onSubscribedCentrals: [central]) else { return false }
        queue = Data(queue.dropFirst(size))
        return true
    }

    override fileprivate func finish() {
        // This side can't hang up in Core Bluetooth. A frame of no length is
        // an error to the other phone, which then does (NearbyLink).
        _ = manager.updateValue(Data([0, 0]), for: outbox, onSubscribedCentrals: [central])
        onFinish(self)
    }
}
