//
//  RelayWebSocket.swift
//  RelayKit
//
//  Real-time channel to the relay. Each binary message is one protobuf
//  ClientFrame (out) or ServerFrame (in). On connect the server drains the
//  offline queue and then sends `.queueDrained`; everything after is live.
//  Delivery is at-least-once: ack envelopes once durably stored, dedup by
//  envelope id.
//
//  One actor per connection; reconnection is up to the caller.
//

import Foundation
import OSLog

public enum RelayEvent: Sendable {
    case envelope(IncomingEnvelope)
    /// The offline queue is delivered; later envelopes are live.
    case queueDrained
    /// A signed remote-wipe command. Verify the signature before wiping.
    case nukeCommand(NukeEvent)
    /// The account's device list changed.
    case deviceListChanged(DeviceListChangedEvent)
    /// How the account signs in changed, from another of its devices
    /// (`kind` as in relay.proto's AccountNotice).
    case accountNotice(kind: String, timeMs: Int64)
    /// The Relay team's update on a report this account filed (relay.proto's
    /// ReportUpdate): which report, its status, and who it was about.
    case reportUpdate(ref: String, status: String, reportedUsername: String, timeMs: Int64)
    /// The connection ended; the stream finishes after this event.
    case disconnected
}

public enum RelayWebSocketError: Error {
    case notConnected
    case connectionClosed
}

public actor RelayWebSocket {
    private let baseURL: URL
    private let credentials: RelayCredentials
    private let session: URLSession
    private let signer: (any RelayRequestSigner)?

    private var task: URLSessionWebSocketTask?
    /// The tunnel's frame ciphers, set once the relay accepts the opening
    /// request; sends wait for it.
    private var frames: RelayTunnel.Frames?
    private var opened: Task<Void, any Error>?
    private var receiveLoop: Task<Void, Never>?
    private var pingLoop: Task<Void, Never>?
    private var nextRequestId: UInt64 = 1
    private var pendingSends: [UInt64: CheckedContinuation<Relay_V1_SendResponse, any Error>] = [:]

    private var eventContinuation: AsyncStream<RelayEvent>.Continuation?
    private let log = Logger(subsystem: "app.relaymsg", category: "websocket")

    /// - Parameter signer: the device auth key, used to sign the upgrade with
    ///   Relay-Sig v2. The relay refuses HTTP Basic once a device has an auth key,
    ///   so pass the same signer as the REST client. Basic is used only without one.
    public init(baseURL: URL, credentials: RelayCredentials, session: URLSession = RelayTLS.sharedSession,
                signer: (any RelayRequestSigner)? = nil) {
        self.baseURL = baseURL
        self.credentials = credentials
        self.session = session
        self.signer = signer
    }

    /// Opens the socket. The stream yields queued envelopes, `.queueDrained`,
    /// then live traffic, and finishes after `.disconnected`.
    public func connect() -> AsyncStream<RelayEvent> {
        disconnectInternal()

        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            let (stream, continuation) = AsyncStream.makeStream(of: RelayEvent.self)
            continuation.finish()
            return stream
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        guard let wsBaseURL = components.url else {
            let (stream, continuation) = AsyncStream.makeStream(of: RelayEvent.self)
            continuation.finish()
            return stream
        }
        // The socket itself is an unauthenticated /v1/t/ws; the signed
        // GET /v1/ws goes inside it, encrypted (RelayTunnel).
        let url = RelayFallback.route(wsBaseURL.appending(path: "v1/t/ws"))
        // Don't set assumesHTTP3Capable. On a device it makes iOS try the
        // WebSocket over QUIC, which the server doesn't support; the connection
        // stalls and is reset (POSIX 57). The handshake must go over TCP.
        let request = URLRequest(url: url)
        var inner = URLRequest(url: baseURL.appending(path: "v1/ws"))
        if let signer {
            // Signed as the server sees it: GET /v1/ws, empty body.
            if !RelaySignature.sign(&inner, credentials: credentials, signer: signer) {
                log.warning("websocket upgrade signing failed")
            }
        } else {
            inner.setValue(credentials.authorizationHeader, forHTTPHeaderField: "Authorization")
        }
        guard let (opening, pending) = try? RelayTunnel.seal(inner) else {
            let (stream, continuation) = AsyncStream.makeStream(of: RelayEvent.self)
            continuation.finish()
            return stream
        }
        log.info("connecting to websocket endpoint")

        #if DEBUG
        if RelayFallback.simulatesBlocked(url.host()) {
            let (stream, continuation) = AsyncStream.makeStream(of: RelayEvent.self)
            continuation.yield(.disconnected)
            continuation.finish()
            return stream
        }
        #endif
        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()

        let (stream, continuation) = AsyncStream.makeStream(of: RelayEvent.self)
        eventContinuation = continuation

        let opened = Task { [weak self] in
            guard let self else { throw RelayWebSocketError.connectionClosed }
            try await self.open(task, opening: opening, pending: pending)
        }
        self.opened = opened
        receiveLoop = Task { [weak self] in
            guard (try? await opened.value) != nil else {
                // Cancelled means a newer connection replaced this one.
                if !Task.isCancelled { await self?.handleDisconnect() }
                return
            }
            await self?.runReceiveLoop(task)
        }
        pingLoop = Task { [weak self] in
            await self?.runPingLoop(task)
        }
        return stream
    }

    public func disconnect() {
        disconnectInternal()
    }

    /// Sends the encrypted opening request and checks the relay's answer.
    private func open(_ task: URLSessionWebSocketTask, opening: Data,
                      pending: RelayTunnel.Pending) async throws {
        try await task.send(.data(opening))
        guard case .data(let answer) = try await task.receive() else { throw RelayWebSocketError.connectionClosed }
        let response = try pending.open(answer)
        guard response.status == 200 else {
            log.warning("websocket refused: \(response.status)")
            throw RelayWebSocketError.connectionClosed
        }
        guard self.task === task else { throw RelayWebSocketError.connectionClosed }
        frames = try pending.frames()
    }

    /// Encrypts a frame and hands it to the socket in this same actor turn,
    /// so frames go out in counter order.
    private func sendFrame(_ data: Data, on task: URLSessionWebSocketTask,
                           completion: @escaping @Sendable ((any Error)?) -> Void) throws {
        guard var cipher = frames else { throw RelayWebSocketError.notConnected }
        let sealed = try cipher.seal(data)
        frames = cipher
        task.send(.data(sealed), completionHandler: completion)
    }

    /// Sends encrypted payloads to a destination mailbox. The proto field is
    /// named `destinationAccount` but the server treats it as an opaque mailbox id.
    public func send(
        to destinationMailbox: String,
        messages: [DeviceMessagePayload],
        clientTimestamp: Int64,
        ephemeral: Bool = false,
        silent: Bool = false,
        noPush: Bool = false
    ) async throws -> SendOutcome {
        guard let task, let opened else { throw RelayWebSocketError.notConnected }
        do { try await opened.value } catch { throw RelayWebSocketError.notConnected }
        guard self.task === task else { throw RelayWebSocketError.notConnected }

        var frame = Relay_V1_ClientFrame()
        let requestId = nextRequestId
        nextRequestId += 1
        frame.id = requestId
        var send = Relay_V1_SendRequest()
        send.destinationAccount = destinationMailbox
        send.messages = messages.map(\.proto)
        send.clientTimestamp = clientTimestamp
        send.ephemeral = ephemeral
        send.silent = silent
        send.noPush = noPush
        frame.send = send

        let data = try frame.serializedData()
        let response = try await withCheckedThrowingContinuation { continuation in
            pendingSends[requestId] = continuation
            do {
                try sendFrame(data, on: task) { [weak self] error in
                    guard let error else { return }
                    Task { await self?.failPendingSend(requestId, error: error) }
                }
            } catch {
                failPendingSend(requestId, error: error)
            }
        }
        return SendOutcome(response)
    }

    /// Confirms durable receipt so the relay drops the envelope from this
    /// device's queue.
    public func ack(envelopeId: String) async throws {
        guard let task, let opened else { throw RelayWebSocketError.notConnected }
        do { try await opened.value } catch { throw RelayWebSocketError.notConnected }
        guard self.task === task else { throw RelayWebSocketError.notConnected }
        var frame = Relay_V1_ClientFrame()
        var ack = Relay_V1_AckRequest()
        ack.envelopeID = envelopeId
        frame.ack = ack
        let data = try frame.serializedData()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            do {
                try sendFrame(data, on: task) { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    // MARK: - Internals

    private func runReceiveLoop(_ task: URLSessionWebSocketTask) async {
        defer { handleDisconnect() }
        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                log.warning("websocket receive failed")
                // Couldn't reach the relay's address at all: find one that
                // answers, so the reconnect goes there.
                if RelayProxy.active == nil, RelayFallback.suggestsBlock(error),
                   let primary = baseURL.host() {
                    _ = await RelayFallback.failover(primary: primary, failedHost: task.originalRequest?.url?.host() ?? primary,
                                                     session: session)
                }
                return
            }
            guard case .data(let sealed) = message else { continue }
            // A frame that doesn't open breaks the counter: reconnect.
            guard var cipher = frames, let data = try? cipher.open(sealed) else {
                log.warning("websocket frame didn't decrypt; reconnecting")
                task.cancel(with: .protocolError, reason: nil)
                return
            }
            ServerContact.shared.noteAnswer()
            frames = cipher
            guard let frame = try? Relay_V1_ServerFrame(serializedBytes: data) else { continue }

            switch frame.payload {
            case .sendResponse(let response):
                pendingSends.removeValue(forKey: response.replyTo)?.resume(returning: response)
            case .envelope(let proto):
                if let envelope = IncomingEnvelope(proto) {
                    eventContinuation?.yield(.envelope(envelope))
                }
            case .queueEmpty:
                eventContinuation?.yield(.queueDrained)
            case .nuke(let nuke):
                eventContinuation?.yield(.nukeCommand(NukeEvent(nuke)))
            case .deviceListChanged(let change):
                eventContinuation?.yield(.deviceListChanged(DeviceListChangedEvent(change)))
            case .accountNotice(let notice):
                eventContinuation?.yield(.accountNotice(kind: notice.kind, timeMs: notice.timeMs))
            case .reportUpdate(let update):
                eventContinuation?.yield(.reportUpdate(ref: update.reportRef, status: update.status,
                                                       reportedUsername: update.reportedUsername, timeMs: update.timeMs))
            case .none:
                break
            }
        }
    }

    /// Pings every 25s. The transport or Cloudflare otherwise tears down idle
    /// sockets silently ("nw_read Operation timed out" on a receive-only device),
    /// and the client only notices on a slow reconnect. A failed ping means the
    /// socket is dead, so tear it down to reconnect right away.
    private func runPingLoop(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, self.task === task else { return }
            let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                task.sendPing { error in cont.resume(returning: error == nil) }
            }
            if ok { ServerContact.shared.noteAnswer() }
            if !ok {
                log.warning("websocket ping failed; forcing reconnect")
                task.cancel(with: .goingAway, reason: nil)
                return
            }
        }
    }

    private func failPendingSend(_ id: UInt64, error: any Error) {
        pendingSends.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func handleDisconnect() {
        pingLoop?.cancel()
        pingLoop = nil
        for continuation in pendingSends.values {
            continuation.resume(throwing: RelayWebSocketError.connectionClosed)
        }
        pendingSends.removeAll()
        eventContinuation?.yield(.disconnected)
        eventContinuation?.finish()
        eventContinuation = nil
        task = nil
        frames = nil
        opened?.cancel()
        opened = nil
    }

    private func disconnectInternal() {
        receiveLoop?.cancel()
        receiveLoop = nil
        pingLoop?.cancel()
        pingLoop = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        if eventContinuation != nil {
            handleDisconnect()
        }
    }
}
