//
//  NearbyService.swift
//  Relay
//
//  Bluetooth messaging in the app (docs/NEARBY.md): watches whether this phone
//  can really reach the relay, runs the nearby engine while Relay is on
//  screen, and tells the UI what's going on.
//

import Foundation
import Observation
import RelayCore
import RelayKit
import SecureStorage
import UIKit

/// Bluetooth messaging settings. Both on unless switched off.
nonisolated enum NearbyPreferences {
    static let enabledKey = "relay.nearby"
    static let helpOthersKey = "relay.nearbyHelpOthers"

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static var helpsOthers: Bool { UserDefaults.standard.object(forKey: helpOthersKey) as? Bool ?? true }
}

/// What a chat says about its connection when it isn't simply online.
enum NearbyStatus: Equatable {
    /// Linked straight to this person's phone.
    case usingBluetooth
    /// Someone else's phone is passing messages to the relay.
    case throughNearbyPhone
    /// No signal, and nobody in reach yet.
    case waiting
    /// No signal, and Bluetooth is off, not allowed or not asked for yet.
    case needsBluetooth
    /// No signal for so long that this phone's certificate has lapsed.
    case needsConnection
}

@Observable
final class NearbyService: NearbyEngineDelegate {
    /// This phone can't reach the relay, or only just can again.
    private(set) var isCutOff = false
    /// The relay is answering this phone directly.
    private(set) var hasServer = true
    private(set) var linkedPeople: Set<String> = []
    private(set) var isCarried = false
    /// Passing requests on for another phone right now.
    private(set) var isHelping = false
    private(set) var availability = NearbyAvailability.unknown
    private(set) var hasCertificate = true
    /// Messages that came or went over Bluetooth.
    private(set) var messageIds: Set<String> = []

    @ObservationIgnored private weak var service: MessagingService?
    @ObservationIgnored private let radio = BluetoothRadio()
    @ObservationIgnored private let engine: NearbyEngine
    @ObservationIgnored private var reachability = ServerReachability()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var probe: Task<Void, Never>?
    @ObservationIgnored private var people: (list: [NearbyContact], at: Date)?
    @ObservationIgnored private var retryAt = Date.distantPast
    @ObservationIgnored private var retryWait: TimeInterval = 15
    @ObservationIgnored private let log = RelayLog("nearby")

    private static let bridgeUseKey = "relay.nearbyBridgeUse"

    init(service: MessagingService) {
        self.service = service
        let use = UserDefaults.standard.data(forKey: Self.bridgeUseKey)
            .flatMap { try? JSONDecoder().decode(BridgeLimiter.DayUse.self, from: $0) }
        engine = NearbyEngine(radio: radio, deviceId: service.credentials.deviceId, limiter: BridgeLimiter(today: use ?? .init()))
        engine.delegate = self
        engine.hasWork = { [weak service] in service?.hasQueued(for: $0) ?? false }
        messageIds = (try? service.storage.messages.nearbyMessageIds()) ?? []
    }

    // MARK: Running

    /// Relay came on screen. Safe to call again.
    func start() {
        guard loop == nil, let service else { return }
        reachability = ServerReachability()
        reachability.pathChanged(satisfied: service.hasNetwork)
        startRadioIfAllowed()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Relay left the screen: no Bluetooth in the background.
    func stop() {
        loop?.cancel()
        loop = nil
        probe?.cancel()
        probe = nil
        engine.stop()
        TunnelDetour.shared.set(nil)
        // Nothing is known until the next check; sends just try.
        isCutOff = false
        hasServer = true
        engine.reachabilityChanged(isCutOff: false, hasServer: true)
    }

    private func startRadioIfAllowed() {
        // Making the radio makes iOS ask, so only once it's been explained
        // and agreed to (askForBluetooth).
        guard NearbyPreferences.isEnabled, BluetoothRadio.hasBeenAsked else { return }
        radio.activate()
        engine.start()
    }

    /// The user agreed on our own explanation: iOS asks now, the first time.
    func askForBluetooth() {
        guard NearbyPreferences.isEnabled else { return }
        radio.activate()
        if loop != nil { engine.start() }
    }

    func settingsChanged() {
        if NearbyPreferences.isEnabled {
            if loop != nil { startRadioIfAllowed() }
        } else {
            engine.stop()
        }
        tick()
    }

    func contactsChanged() {
        people = nil
        engine.contactsChanged()
    }

    func pathChanged(online: Bool) { reachability.pathChanged(satisfied: online) }

    private func tick() {
        guard let service, loop != nil else { return }
        if let answer = ServerContact.shared.lastAnswer { reachability.answered(at: answer) }
        reachability.tick()
        if probe == nil, reachability.wantsProbe(lastFailure: ServerContact.shared.lastFailure) { startProbe(service) }
        reachabilityMayHaveChanged(service)
        if isCutOff, !hasCertificate, service.savedSenderCertificate() != nil { hasCertificate = true }

        var settings = NearbyEngine.Settings()
        settings.isOn = NearbyPreferences.isEnabled
        settings.helpsOthers = NearbyPreferences.helpsOthers
        settings.isSaving = service.isLowDataMode || ProcessInfo.processInfo.isLowPowerModeEnabled
        engine.settings = settings
        engine.isEager = service.openDirectPeer
            .map { service.hasUndelivered(to: $0) } ?? false
        if people.map({ Date().timeIntervalSince($0.at) > 15 }) ?? true {
            // Also drops links that a block or Panic Mode has ruled out.
            people = nil
            engine.contactsChanged()
        }
        engine.tick()

        if mayReachServer, Date() >= retryAt {
            // Something may have failed without the connection going away.
            retryAt = Date().addingTimeInterval(retryWait)
            retryWait = min(retryWait * 2, 600)
            service.sendEverythingQueued()
        }
    }

    private func startProbe(_ service: MessagingService) {
        let started = Date()
        reachability.probeStarted(now: started)
        probe = Task { [weak self, api = service.api] in
            let ok = await api.probe()
            guard let self, !Task.isCancelled else { return }
            self.probe = nil
            if !ok { self.reachability.probeFailed(startedAt: started) }
        }
    }

    private func reachabilityMayHaveChanged(_ service: MessagingService) {
        guard isCutOff != reachability.isCutOff || hasServer != reachability.hasServer else { return }
        let hadServer = hasServer
        isCutOff = reachability.isCutOff
        hasServer = reachability.hasServer
        log.info("reach: cut off \(isCutOff), relay answering \(hasServer)")
        engine.reachabilityChanged(isCutOff: isCutOff, hasServer: hasServer)
        updateDetour()
        if isCutOff { hasCertificate = service.savedSenderCertificate() != nil }
        if hasServer, !hadServer { routeAppeared(service) }
        if !hasServer, hadServer { service.connectionLost() }
    }

    // MARK: Routes

    /// A send to the relay could work: directly, or through a nearby phone.
    var mayReachServer: Bool { hasServer || TunnelDetour.shared.isActive }

    private func updateDetour() {
        let engine = engine
        let wanted = !hasServer && engine.canCarry
        guard wanted != TunnelDetour.shared.isActive else { return }
        if wanted {
            TunnelDetour.shared.set { request in try await engine.carry(request) }
        } else {
            TunnelDetour.shared.set(nil)
        }
        isCarried = wanted
        if wanted, let service { routeAppeared(service) }
    }

    private func routeAppeared(_ service: MessagingService) {
        retryWait = 15
        retryAt = Date().addingTimeInterval(retryWait)
        service.routeAppeared()
    }

    func device(of peer: String) -> UInt32? { engine.remoteDevice(of: peer) }

    func send(_ envelope: Data, to peer: String) async -> Bool { await engine.send(envelope: envelope, to: peer) }

    // MARK: For the UI

    /// Nil when there's nothing to say: the phone is online and this chat
    /// isn't using Bluetooth.
    func status(forPeer peer: String?) -> NearbyStatus? {
        if let peer, linkedPeople.contains(peer) { return .usingBluetooth }
        guard isCutOff, !hasServer else { return nil }
        if isCarried { return .throughNearbyPhone }
        guard NearbyPreferences.isEnabled else { return .waiting }
        if !hasCertificate { return .needsConnection }
        switch availability {
        case .off, .denied: return .needsBluetooth
        case .unknown: return BluetoothRadio.hasBeenAsked ? .waiting : .needsBluetooth
        case .ready, .unsupported: return .waiting
        }
    }

    func mark(messageId: String) {
        try? service?.storage.messages.markNearby(messageId: messageId)
        messageIds.insert(messageId)
    }

    // MARK: NearbyEngineDelegate

    func nearbyContacts() -> [NearbyContact] {
        if let people { return people.list }
        let list = service?.peopleForNearby() ?? []
        people = (list, Date())
        return list
    }

    func nearbyReceived(envelope: Data, from contact: String) async -> Bool {
        await service?.receiveNearby(envelope, from: contact) ?? false
    }

    func nearbyLinked(contact: String) {
        log.info("linked to a contact over Bluetooth")
        guard let service else { return }
        Task { await service.catchUpNearby(contact) }
    }

    func nearbyForward(_ request: Data) async throws -> Data {
        guard let service else { throw URLError(.cancelled) }
        return try await service.api.forwardSealed(request)
    }

    func nearbyChanged() {
        linkedPeople = engine.linkedContacts
        isHelping = engine.isHelping
        availability = engine.availability
        updateDetour()
    }

    func nearbyBridged(_ use: BridgeLimiter.DayUse) {
        if let data = try? JSONEncoder().encode(use) { UserDefaults.standard.set(data, forKey: Self.bridgeUseKey) }
    }
}

extension MessagingService {
    /// The person whose one-to-one chat is open.
    fileprivate var openDirectPeer: String? {
        conversations.first { $0.id == activeConversationId && !$0.isGroup }?.peerAccount
    }

    /// The relay can be reached again, directly or through a nearby phone.
    func routeAppeared() {
        sendEverythingQueued()
        guard nearby.hasServer else { return }
        backoffSleep?.cancel()
        Task { await resendPendingSends() }
    }

    /// The relay has stopped answering. A socket on a dead connection can take
    /// a long time to notice, so start over now.
    func connectionLost() {
        guard socketLive, let socket else { return }
        Task { await socket.disconnect() }
    }
}
