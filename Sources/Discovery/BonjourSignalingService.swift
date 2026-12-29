#if canImport(Network)
import Foundation
import Network
import Permissions
import SharedModels
import SharedProtocol
import SharedUtilities
import TransportWebRTC
import os

private final class OneShotResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var hasResumed = false

    func tryOpen() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !hasResumed else { return false }
        hasResumed = true
        return true
    }
}

/// Concrete signaling service that uses Network.framework TCP connections
/// for exchanging signaling messages between the host and client.
///
/// - **Host mode**: Listens for incoming TCP connections on the Bonjour-advertised port.
///   When a client connects, messages are exchanged over the TCP stream.
/// - **Client mode**: Connects to the host's resolved Bonjour endpoint for signaling.
///
/// Messages are length-prefixed JSON: `[4-byte big-endian length][JSON payload]`.
public final class BonjourSignalingService: @unchecked Sendable {
    private let lock = NSLock()
    private let coder = JSONSignalingMessageCoder()
    private let logger = Logger(subsystem: "com.remotedesktop.discovery", category: "Signaling")

    // Host-side
    private var listener: NWListener?
    private var tlsListener: NWListener?
    private var serverConnection: NWConnection? {
        didSet { if serverConnection !== oldValue { liveConnectionSenderFingerprint = nil } }
    }
    /// Key fingerprint of the last verified sender on the live connection. The live connection
    /// is protected from newcomers only when this is a peer the trust gate has approved
    /// (`isLiveConnectionProtected`); a signature alone proves nothing, anyone can make a key.
    private var liveConnectionSenderFingerprint: String?
    /// A newcomer that arrived while a live connection exists. It replaces that connection only
    /// after a verified message from it (see promoteParkedConnection).
    private var pendingServerConnection: NWConnection?
    private var verifiedMessageCounts: [ObjectIdentifier: Int] = [:]
    private static let maxVerifiedMessagesPerConnection = 48
    /// The parked connection has asked for the host key bundle. Its device may now be showing
    /// its user the fingerprint prompt, which takes longer than `parkedConnectionTimeout`, so it
    /// is no longer dropped as unproven. It still cannot take over until it sends something
    /// else, and a newer connection still replaces it.
    // ponytail: no upper bound once it has asked (one socket, displaced by any newcomer). Add a
    // ceiling if parked sockets ever need accounting.
    private var parkedConnectionAskedForKey = false
    /// How long a parked connection may stay silent. Internal so tests need not wait it out.
    var parkedConnectionTimeout: TimeInterval = 10
    /// Hard upper bound for a parked connection even after it requests the host key bundle,
    /// preventing an unauthenticated peer from squatting the parked slot forever.
    var parkedConnectionKeyExchangeTimeout: TimeInterval = 90

    // Client-side
    private var clientConnection: NWConnection?

    // Shared
    private var messageContinuation: AsyncThrowingStream<VersionedSignalingMessage, Error>.Continuation?
    /// Messages received before a consumer subscribes (fast-LAN / reconnect window) are buffered here
    /// under `lock` instead of being dropped, then drained when receiveMessages() is called.
    private var pendingMessages: [VersionedSignalingMessage] = []
    private var _isListening = false
    private var _isConnected = false
    private var _tlsListeningPort: UInt16?

    // Identity
    /// The local peer identity to use in signaling envelopes.
    /// Set this before connecting so outgoing messages carry a stable, recognizable identity.
    public var localPeer: SignalingPeer?

    // Security
    /// Set to true to require TLS on all connections.
    public var requireTLS: Bool = false
    /// The connection PIN used to derive the TLS pre-shared key.
    public var connectionPIN: String?
    /// Rate limiter for incoming connections.
    ///
    /// The budget must accommodate a legitimate client reconnect sweep: `reconnectLast` retries up
    /// to three times, each sweep can try several candidate endpoints (LAN + Tailscale), and a
    /// TLS-capable host may see a TLS socket and a plaintext one per attempt. A tighter limit let a
    /// client's own failed attempts exhaust the window, after which every reconnect is refused at
    /// TCP accept — before the client can send anything that would identify it as trusted. That is
    /// an unrecoverable lockout, not rate limiting.
    public let rateLimiter = ConnectionSecurity.ConnectionRateLimiter(maxAttempts: 30, windowSeconds: 60)
    /// Breadcrumbs for the exported report. Most refusals happen here, before the coordinator
    /// sees anything, so without this they leave no trace. Called on Network.framework queues.
    public var onDiagnostic: (@Sendable (EventLogItem) -> Void)?
    private var lastDiagnosticAt: [String: Date] = [:]
    private var _localNetworkDenied = false
    /// The system refused this app's last outgoing connection for lack of Local Network access.
    public var localNetworkDenied: Bool { lock.withLock { _localNetworkDenied } }

    /// Records a breadcrumb. Each `message` is written at most once per 10 s, so a peer hammering
    /// the port cannot push the rest of the history out of the log: anything that varies per
    /// connection belongs in `metadata`, never in `message`.
    func note(_ severity: EventSeverity, _ message: String, metadata: [String: String] = [:]) {
        guard let onDiagnostic else { return }
        let now = Date()
        let isRepeat = lock.withLock {
            if let last = lastDiagnosticAt[message], now.timeIntervalSince(last) < 10 { return true }
            lastDiagnosticAt[message] = now
            return false
        }
        guard !isRepeat else { return }
        onDiagnostic(EventLogItem(timestamp: now, severity: severity, category: "Signaling", message: message, metadata: metadata))
    }

    /// Local identity key used to sign outgoing signaling messages.
    public var identityService: CryptoIdentityService?
    /// Reject unsigned signaling messages by default.
    public var enforceSignedMessages: Bool = true

    /// Fingerprints of peers this host has *approved* through the trust gate.
    ///
    /// A verified signature only proves the sender owns the key it signed with — anyone can
    /// generate a keypair. Clearing a peer's connection budget on signature verification alone
    /// would let an unauthenticated peer erase its own flood budget indefinitely and defeat the
    /// rate limiter. The budget is therefore only cleared for a fingerprint the user has actually
    /// trusted, which is what a reconnecting client is.
    private var trustedPeerFingerprints: Set<String> = []
    private let maxTrustedFingerprints = 256

    /// Record a peer the trust gate has approved, so its later reconnects are not blocked by the
    /// sockets its own failed attempts consumed.
    public func noteTrustedPeer(fingerprint: String) {
        let normalized = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !trustedPeerFingerprints.contains(normalized) else { return }
        if trustedPeerFingerprints.count >= maxTrustedFingerprints {
            trustedPeerFingerprints.removeAll()
        }
        trustedPeerFingerprints.insert(normalized)
    }

    /// Internal (not private) so the trust-gated budget clearing is unit-testable, matching
    /// `shouldAcceptMessage` above.
    func isTrustedPeer(_ fingerprint: String?) -> Bool {
        guard let fingerprint else { return false }
        let normalized = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        return lock.withLock { trustedPeerFingerprints.contains(normalized) }
    }

    /// The TLS listener is deliberately exposed as state rather than inferred from
    /// the host fingerprint. A fingerprint can exist while the TLS socket failed to
    /// bind (for example while another host product owns the port).
    public var tlsListeningPort: UInt16? {
        lock.withLock { _tlsListeningPort }
    }
    /// Recently seen signaling envelope IDs for replay protection.
    private var seenEnvelopeIDs: [UUID: Date] = [:]
    private static let maxReplayCacheEntries = 20_000
    private let maxSignalingMessageBytes = 16 * 1024
    private let replayWindowSeconds: TimeInterval = 30
    private let clockSkewAllowanceSeconds: TimeInterval = 30

    public init() {}

    deinit {
        listener?.cancel()
        tlsListener?.cancel()
        serverConnection?.cancel()
        pendingServerConnection?.cancel()
        clientConnection?.cancel()
        messageContinuation?.finish()
    }

    // MARK: - Host: Listen

    /// Start listening for signaling connections on the given port.
    /// Pass port 0 to let the OS assign a port.
    public func startListening(port: UInt16 = 0) throws -> UInt16 {
        let params: NWParameters
        if requireTLS, let pin = connectionPIN {
            let psk = ConnectionSecurity.deriveKey(from: pin)
            params = ConnectionSecurity.tlsTCPParameters(psk: psk)
        } else {
            if requireTLS {
                throw SignalingError.tlsConfigurationInvalid
            }
            params = ConnectionSecurity.keepaliveTCPParameters()
        }
        let requestedPort: NWEndpoint.Port
        if port == 0 {
            requestedPort = .any
        } else if let validPort = NWEndpoint.Port(rawValue: port) {
            requestedPort = validPort
        } else {
            throw SignalingError.listenerFailed
        }
        let l = try NWListener(using: params, on: requestedPort)

        let assignedPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
        let semaphore = DispatchSemaphore(value: 0)

        l.stateUpdateHandler = { [weak self, weak l] state in
            switch state {
            case .ready:
                let port = l?.port?.rawValue
                assignedPort.withLock { $0 = port }
                semaphore.signal()
            case .failed(let error):
                self?.logger.error("Signaling listener failed: \(error.localizedDescription)")
                self?.note(.error, "The port devices connect to stopped working", metadata: ["port": "\(port)", "error": "\(error)"])
                semaphore.signal()
            case .cancelled:
                semaphore.signal()
            default:
                break
            }
        }

        l.newConnectionHandler = { [weak self] conn in
            self?.handleIncomingConnection(conn, secure: self?.requireTLS == true)
        }

        // .userInitiated keeps this accept queue serviced even when the host app is backgrounded
        // and the Mac is locked/idle. A default-QoS queue gets demoted in that state, so the
        // kernel completes the TCP handshake on the signaling port but newConnectionHandler never
        // runs in time — the host looks "online but unreachable" until the app is foregrounded
        // (an inbound SSH/Codex hit lands on a separate daemon and never raises the app's QoS).
        let listenerQueue = DispatchQueue(label: "com.remotedesktop.signaling.listener", qos: .userInitiated)
        l.start(queue: listenerQueue)

        _ = semaphore.wait(timeout: .now() + 5)

        guard let port = assignedPort.withLock({ $0 }) else {
            l.stateUpdateHandler = nil
            l.cancel()
            throw SignalingError.listenerFailed
        }

        lock.lock()
        listener = l
        _isListening = true
        lock.unlock()

        logger.info("Signaling listener started on port \(port)")
        return port
    }

    /// Start a TLS-PSK listener on `port` alongside the plain listener.
    /// `pin` is the host's public-key fingerprint; it is used to derive the PSK so
    /// only clients that already know the fingerprint can complete the TLS handshake.
    /// Returns the port actually bound.  Throws if the listener cannot start.
    public func startTLSListening(pin: String, port: UInt16 = 0) throws -> UInt16 {
        let psk = ConnectionSecurity.deriveKey(from: pin)
        let params = ConnectionSecurity.tlsTCPParameters(psk: psk)

        let requestedPort: NWEndpoint.Port
        if port == 0 {
            requestedPort = .any
        } else if let validPort = NWEndpoint.Port(rawValue: port) {
            requestedPort = validPort
        } else {
            throw SignalingError.listenerFailed
        }

        let l = try NWListener(using: params, on: requestedPort)

        let assignedPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
        let semaphore = DispatchSemaphore(value: 0)

        l.stateUpdateHandler = { [weak self, weak l] state in
            switch state {
            case .ready:
                let port = l?.port?.rawValue
                assignedPort.withLock { $0 = port }
                semaphore.signal()
            case .failed(let error):
                self?.logger.error("TLS signaling listener failed: \(error.localizedDescription)")
                self?.note(.error, "The encrypted port devices connect to stopped working", metadata: ["port": "\(port)", "error": "\(error)"])
                semaphore.signal()
            case .cancelled:
                semaphore.signal()
            default:
                break
            }
        }

        l.newConnectionHandler = { [weak self] conn in
            self?.handleIncomingConnection(conn, secure: true)
        }

        // Same reason as the plain listener: stay serviced while backgrounded/locked.
        let tlsQueue = DispatchQueue(label: "com.remotedesktop.signaling.tls-listener", qos: .userInitiated)
        l.start(queue: tlsQueue)

        _ = semaphore.wait(timeout: .now() + 5)

        guard let p = assignedPort.withLock({ $0 }) else {
            l.stateUpdateHandler = nil
            l.cancel()
            throw SignalingError.listenerFailed
        }

        lock.lock()
        tlsListener = l
        _tlsListeningPort = p
        _isListening = true
        lock.unlock()

        logger.info("TLS signaling listener started on port \(p)")
        return p
    }

    private func handleIncomingConnection(_ conn: NWConnection, secure: Bool) {
        // Rate-limit by remote IP
        let remoteIP: String
        switch conn.endpoint {
        case .hostPort(let host, _):
            remoteIP = "\(host)"
        default:
            remoteIP = "unknown"
        }
        guard rateLimiter.shouldAllow(ip: remoteIP) else {
            logger.warning("Rate-limited signaling connection from \(remoteIP)")
            note(.warning, "Turned a device away: too many attempts in a minute", metadata: ["from": remoteIP])
            conn.cancel()
            return
        }

        lock.lock()
        if isLiveConnectionProtected {
            // An approved device's live connection is kept until this one proves itself with a
            // verified message. Any TCP connect used to cancel it, so a port probe or a stray
            // socket could break a session's signaling. A parked connection that never speaks is
            // dropped after 10 s.
            //
            // Only an approved device gets this. If any ready socket did, two idle sockets from
            // a peer nobody approved (one live, one parked) would turn every other device away.
            if pendingServerConnection != nil {
                // One parked newcomer at a time. Cancelling the parked one let any TCP prober cut
                // off a device in the middle of pairing; the newcomer waits its turn instead.
                lock.unlock()
                note(.warning, "Turned a device away: another one is already waiting", metadata: ["from": remoteIP])
                conn.cancel()
                return
            }
            pendingServerConnection = conn
            parkedConnectionAskedForKey = false
            let timeout = parkedConnectionTimeout
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.dropParkedConnectionIfStillUnproven(conn)
            }
        } else {
            // Replace a stale or unready connection so fast reconnect attempts are accepted, and
            // equally a ready one whose device has not been approved: the latest connection wins.
            serverConnection?.cancel()
            serverConnection = conn
            _isConnected = true
            lock.unlock()
        }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.logger.info("Signaling client connected")
                self.note(.info, "A device reached this Mac", metadata: ["from": remoteIP, "encrypted": secure ? "yes" : "no"])
                self.startReceiving(on: conn, remoteIP: remoteIP)
            case .failed(let error):
                self.logger.error("Signaling connection failed: \(error.localizedDescription)")
                self.note(.warning, secure
                    ? "A device could not complete the encrypted handshake. It may remember an older identity of this Mac"
                    : "A device's connection failed", metadata: ["from": remoteIP, "error": "\(error)"])
                // Don't finish the message continuation here — the listener
                // stays alive and may accept a new client connection.  The
                // receive loop on this connection will stop on its own.
                self.lock.lock()
                if self.serverConnection === conn {
                    self.serverConnection = nil
                    self._isConnected = false
                }
                if self.pendingServerConnection === conn { self.pendingServerConnection = nil }
                self.verifiedMessageCounts[ObjectIdentifier(conn)] = nil
                self.lock.unlock()
                // Network.framework releases this handler — which captures `conn` —
                // only once the connection is cancelled. A failed one left as is
                // stayed alive with its socket for the rest of the app's life.
                conn.cancel()
            case .cancelled:
                self.lock.lock()
                if self.serverConnection === conn {
                    self.serverConnection = nil
                    self._isConnected = false
                }
                if self.pendingServerConnection === conn { self.pendingServerConnection = nil }
                self.verifiedMessageCounts[ObjectIdentifier(conn)] = nil
                self.lock.unlock()
            default:
                break
            }
        }
        // Keep the offer/answer exchange responsive while backgrounded/locked (see listener above).
        let serverQueue = DispatchQueue(label: "com.remotedesktop.signaling.server", qos: .userInitiated)
        conn.start(queue: serverQueue)
    }

    // MARK: - Client: Connect

    /// Connect to a host's signaling endpoint.
    public func connect(host: String, port: UInt16) async throws {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw SignalingError.connectionFailed
        }
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: endpointPort
        )
        let params: NWParameters
        if requireTLS, let pin = connectionPIN {
            let psk = ConnectionSecurity.deriveKey(from: pin)
            params = ConnectionSecurity.tlsTCPParameters(psk: psk)
        } else {
            if requireTLS {
                throw SignalingError.tlsConfigurationInvalid
            }
            params = ConnectionSecurity.keepaliveTCPParameters()
        }
        let conn = NWConnection(to: endpoint, using: params)

        storeClientConnection(conn)

        // Use a dedicated serial queue so state callbacks are serialised
        let connQueue = DispatchQueue(label: "com.remotedesktop.signaling.connect")

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let resumeGate = OneShotResumeGate()
                conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard resumeGate.tryOpen() else { return }
                        self.setConnected(true)
                        self.logger.info("Signaling connected")
                        self.note(.info, "Reached the Mac", metadata: ["port": "\(port)"])
                        self.startReceiving(on: conn)
                        continuation.resume()
                    case .failed(let error):
                        guard resumeGate.tryOpen() else { return }
                        self.logger.error("Signaling connect failed: \(error.localizedDescription)")
                        self.note(.warning, "Could not reach the Mac", metadata: ["port": "\(port)", "error": "\(error)"])
                        continuation.resume(throwing: error)
                    case .waiting(let error):
                        let denied = conn.currentPath?.unsatisfiedReason == .localNetworkDenied
                        self.lock.withLock { self._localNetworkDenied = denied }
                        self.note(.warning, denied
                            ? "The system blocked the connection: Local Network access is off for this app"
                            : "Waiting for the Mac to answer", metadata: ["port": "\(port)", "error": "\(error)"])
                        // Refused: the Mac answered and nothing listens there. Waiting cannot
                        // help, and a reconnect would spend the whole timeout on every address.
                        if case .posix(.ECONNREFUSED) = error {
                            guard resumeGate.tryOpen() else { return }
                            conn.cancel()
                            continuation.resume(throwing: error)
                            return
                        }
                        // On LAN with peer-to-peer, .waiting is a normal transient
                        // state before .ready.  Log it and let the outer timeout handle
                        // truly unreachable hosts.
                        self.logger.info("Signaling connect waiting: \(error.localizedDescription)")
                    case .cancelled:
                        guard resumeGate.tryOpen() else { return }
                        continuation.resume(throwing: CancellationError())
                    default:
                        break
                    }
                }
                conn.start(queue: connQueue)
            }
        } onCancel: {
            conn.cancel()
        }
    }

    // MARK: - Receive

    private func startReceiving(on conn: NWConnection, remoteIP: String? = nil) {
        readLengthPrefixedMessage(on: conn, remoteIP: remoteIP)
    }

    private func storeClientConnection(_ connection: NWConnection) {
        lock.lock()
        clientConnection = connection
        lock.unlock()
    }

    private func setConnected(_ isConnected: Bool) {
        lock.lock()
        _isConnected = isConnected
        lock.unlock()
    }

    private func readLengthPrefixedMessage(on conn: NWConnection, remoteIP: String? = nil) {
        // Read 4-byte length header
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            guard let self else { return }
            guard let data, data.count == 4 else {
                // Connection dropped — stop the receive loop for THIS connection.
                // On the client side (outgoing connection) finish the message stream so
                // the consumer can detect the drop immediately rather than waiting for a
                // negotiation timeout.  On the host side the listener stays alive across
                // individual client disconnections, so we must NOT finish the stream.
                let isClientConn = self.lock.withLock { conn === self.clientConnection }
                if isClientConn {
                    let streamError: Error = error ?? SignalingError.notConnected
                    if let error { self.logger.warning("Signaling receive ended: \(error.localizedDescription)") }
                    else { self.logger.info("Signaling connection closed by peer") }
                    self.messageContinuation?.finish(throwing: streamError)
                } else {
                    if let error { self.logger.warning("Signaling receive ended: \(error.localizedDescription)") }
                    else { self.logger.info("Signaling connection closed by peer") }
                    self.note(.info, "The connection closed", metadata: ["from": remoteIP ?? "unknown"])
                    // Release it: the .cancelled handler clears it as the live or
                    // parked connection. Without this, a peer that hung up left the
                    // host "connected" and leaked the connection and its socket.
                    conn.cancel()
                }
                return
            }
            var lenBE: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &lenBE) { data.copyBytes(to: $0) }
            let payloadLen = Int(UInt32(bigEndian: lenBE))

            guard payloadLen > 0, payloadLen <= self.maxSignalingMessageBytes else {
                self.logger.error("Invalid signaling message length: \(payloadLen)")
                self.note(.warning, "Refused a message of an impossible size", metadata: ["from": remoteIP ?? "host", "bytes": "\(payloadLen)"])
                conn.cancel()
                return
            }

            // Read payload
            conn.receive(minimumIncompleteLength: payloadLen, maximumLength: payloadLen) { [weak self] payload, _, isComplete, error in
                guard let self else { return }
                if let payload {
                    do {
                        let decodedMessage = try self.coder.decode(payload)
                        // Enforce minimum protocol version and verify signature against the
                        // exact wire payload BEFORE normalizing any sender metadata fields.
                        if decodedMessage.minimumProtocolVersion > RemoteDesktopConstants.protocolVersion {
                            self.logger.warning("Rejected message requiring protocol v\(decodedMessage.minimumProtocolVersion), we support v\(RemoteDesktopConstants.protocolVersion)")
                            self.note(.warning, "Refused a message: the other device needs a newer version of this app", metadata: [
                                "from": remoteIP ?? "host", "needs": "\(decodedMessage.minimumProtocolVersion)", "have": "\(RemoteDesktopConstants.protocolVersion)"
                            ])
                            // Waiting cannot help: say so now instead of timing out.
                            if self.lock.withLock({ conn === self.clientConnection }) {
                                self.messageContinuation?.finish(throwing: SignalingError.newerAppRequired)
                            }
                        } else if !self.verifySignalingMessage(decodedMessage) {
                            self.logger.warning("Rejected signaling message due to signature verification failure")
                            self.note(.warning, "Refused a message: its signature did not verify", metadata: [
                                "from": remoteIP ?? "host", "kind": decodedMessage.envelope.event.kind.rawValue, "protocol": "\(decodedMessage.envelope.protocolVersion)"
                            ])
                        } else if !self.shouldAcceptMessage(decodedMessage) {
                            self.logger.warning("Rejected signaling message due to replay/timestamp validation")
                            let apart = Int(abs(decodedMessage.envelope.sentAt.timeIntervalSinceNow))
                            self.note(.warning, apart >= Int(self.replayWindowSeconds)
                                ? "Refused a message: the two devices' clocks do not agree. Turn on automatic date and time on both"
                                : "Refused a message that was already used once",
                                metadata: ["from": remoteIP ?? "host", "secondsApart": "\(apart)"])
                        } else if !self.admitVerifiedMessage(on: conn) {
                            self.logger.warning("Signaling connection exceeded its message allowance; closing it")
                            self.note(.warning, "Closed a connection that sent too many messages", metadata: ["from": remoteIP ?? "host"])
                            conn.cancel()
                        } else {
                            var normalizedMessage = decodedMessage
                            if self.enforceSignedMessages, let senderPublicKey = decodedMessage.senderPublicKey {
                                let derivedFingerprint = CryptoIdentityService.fingerprint(of: senderPublicKey)
                                normalizedMessage.envelope.sender.publicKeyFingerprint = derivedFingerprint
                            }
                            // Clear this peer's connection budget only once the host has
                            // actually trusted it. A healthy client's reconnect attempts must
                            // not be permanently blocked by the sockets its own earlier
                            // failed attempts consumed — but a merely *self-signed* peer must
                            // not be able to erase its flood budget (see noteTrustedPeer).
                            let senderFingerprint = normalizedMessage.envelope.sender.publicKeyFingerprint
                            let senderIsTrusted = self.isTrustedPeer(senderFingerprint)
                            if let remoteIP, senderIsTrusted {
                                self.rateLimiter.reset(ip: remoteIP)
                            }
                            // A key request only asks for public keys, so it must not take over the live
                            // connection. When a live trusted session is active (`isLiveConnectionProtected`),
                            // an untrusted parked peer must NEVER evict `serverConnection`:
                            // - `.offer` receives `.hostBusy` directly on the parked socket without cancelling `serverConnection`.
                            // - `.hostBusy` and all other mid-session frames are rejected and dropped on the parked socket.
                            if case .hostKeyRequest(let request) = normalizedMessage.envelope.event {
                                // Answered here, never queued for the coordinator.
                                self.answerHostKeyRequest(request, envelope: normalizedMessage.envelope, on: conn)
                            } else if self.shouldAnswerHostBusyOnParkedConnection(conn, event: normalizedMessage.envelope.event, senderIsTrusted: senderIsTrusted) {
                                self.logger.info("Responding hostBusy on parked socket to protect active trusted signaling session")
                                self.note(.info, "Told a device this Mac is busy with another one", metadata: ["from": remoteIP ?? "unknown"])
                                self.answerHostBusyOnParkedConnection(envelope: normalizedMessage.envelope, on: conn)
                                return
                            } else if !self.canPromoteIfParked(conn, event: normalizedMessage.envelope.event, senderIsTrusted: senderIsTrusted) {
                                self.logger.warning("Rejected unauthenticated parked connection attempt to evict protected signaling session")
                                self.note(.warning, "Turned a device away: an approved device is connected", metadata: ["from": remoteIP ?? "unknown"])
                                conn.cancel()
                                return
                            } else {
                                self.promoteParkedConnection(conn)
                                self.lock.lock()
                                if self.serverConnection === conn {
                                    self.liveConnectionSenderFingerprint = senderFingerprint
                                }
                                if let continuation = self.messageContinuation {
                                    self.lock.unlock()
                                    continuation.yield(normalizedMessage)
                                } else {
                                    // No consumer yet — buffer (don't drop) so an offer/answer that beats
                                    // the subscriber isn't lost. Capped so a flood can't grow unbounded.
                                    self.pendingMessages.append(normalizedMessage)
                                    if self.pendingMessages.count > 32 { self.pendingMessages.removeFirst() }
                                    self.lock.unlock()
                                }
                            }
                        }
                    } catch {
                        self.logger.error("Failed to decode signaling message: \(error.localizedDescription)")
                        self.note(.warning, "Refused a message this version cannot read", metadata: ["from": remoteIP ?? "host"])
                    }
                }
                if let error {
                    self.logger.warning("Signaling payload receive error: \(error.localizedDescription)")
                    if conn.state == .ready {
                        self.readLengthPrefixedMessage(on: conn, remoteIP: remoteIP)
                    } else {
                        conn.cancel()
                    }
                    return
                }
                if payload == nil && isComplete {
                    conn.cancel()
                    return
                }
                self.readLengthPrefixedMessage(on: conn, remoteIP: remoteIP)
            }
        }
    }

    // MARK: - Send

    private var activeConnection: NWConnection? {
        lock.withLock { clientConnection ?? serverConnection }
    }

    private func sendRaw(_ data: Data) async throws {
        guard let conn = activeConnection, conn.state == .ready else {
            throw SignalingError.notConnected
        }
        let frame = Self.lengthPrefixed(data)
        return try await withCheckedThrowingContinuation { continuation in
            conn.send(content: frame, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private static func lengthPrefixed(_ data: Data) -> Data {
        var frame = Data(capacity: 4 + data.count)
        var lenBE = UInt32(data.count).bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
        frame.append(data)
        return frame
    }

    /// A connection gets a fixed number of verified messages (a key request, an offer, its ICE
    /// candidates). A legitimate client needs far fewer. Without the limit one socket could fill
    /// the replay cache and refuse everyone else until entries aged out.
    private func admitVerifiedMessage(on conn: NWConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let key = ObjectIdentifier(conn)
        let count = (verifiedMessageCounts[key] ?? 0) + 1
        verifiedMessageCounts[key] = count
        return count <= Self.maxVerifiedMessagesPerConnection
    }

    /// Call with `lock` held. True while the live connection is ready and its last verified
    /// sender is a peer the trust gate approved in this process (see `noteTrustedPeer`).
    private var isLiveConnectionProtected: Bool {
        guard let live = serverConnection, live.state == .ready,
              let fingerprint = liveConnectionSenderFingerprint else { return false }
        return trustedPeerFingerprints.contains(fingerprint)
    }

    /// Makes a parked connection the live one once it has sent a verified message. Replies go
    /// over the live connection, so promotion must happen before the message is handled.
    private func promoteParkedConnection(_ conn: NWConnection) {
        lock.lock()
        guard pendingServerConnection === conn else {
            lock.unlock()
            return
        }
        pendingServerConnection = nil
        let previous = serverConnection
        serverConnection = conn
        _isConnected = true
        lock.unlock()
        previous?.cancel()
    }

    private func shouldAnswerHostBusyOnParkedConnection(
        _ conn: NWConnection,
        event: SignalingEvent,
        senderIsTrusted: Bool
    ) -> Bool {
        let isParkedAndProtected = lock.withLock {
            pendingServerConnection === conn && isLiveConnectionProtected
        }
        guard isParkedAndProtected, !senderIsTrusted else { return false }
        if case .offer = event {
            return true
        }
        return false
    }

    private func answerHostBusyOnParkedConnection(envelope: SignalingEnvelope, on conn: NWConnection) {
        let sender = localPeer ?? SignalingPeer(id: UUID(), role: .host)
        let busy = HostBusyMessage(hostID: sender.id, activeSessionID: nil, retryAfter: 5)
        let reply = VersionedSignalingMessage(envelope: SignalingEnvelope(
            protocolVersion: RemoteDesktopConstants.protocolVersion,
            sessionID: envelope.sessionID,
            sender: sender,
            recipient: envelope.sender,
            event: .hostBusy(busy)
        ))
        lock.lock()
        if pendingServerConnection === conn {
            pendingServerConnection = nil
            parkedConnectionAskedForKey = false
        }
        lock.unlock()
        if let signed = try? signMessageIfNeeded(reply),
           let data = try? coder.encode(signed) {
            conn.send(content: Self.lengthPrefixed(data), completion: .contentProcessed { _ in
                conn.cancel()
            })
        } else {
            conn.cancel()
        }
    }

    private func canPromoteIfParked(_ conn: NWConnection, event: SignalingEvent, senderIsTrusted: Bool) -> Bool {
        let isParkedAndProtected = lock.withLock {
            pendingServerConnection === conn && isLiveConnectionProtected
        }
        guard isParkedAndProtected, !senderIsTrusted else { return true }
        // Untrusted parked peers may never evict a protected live trusted session
        // (neither via `.hostBusy`, `.offer`, nor mid-session control frames).
        return false
    }

    private func dropParkedConnectionIfStillUnproven(_ conn: NWConnection) {
        lock.lock()
        guard pendingServerConnection === conn, !parkedConnectionAskedForKey else {
            lock.unlock()
            return
        }
        pendingServerConnection = nil
        lock.unlock()
        conn.cancel()
    }

    private func dropParkedConnectionAfterHardCeiling(_ conn: NWConnection) {
        lock.lock()
        guard pendingServerConnection === conn else {
            lock.unlock()
            return
        }
        pendingServerConnection = nil
        parkedConnectionAskedForKey = false
        lock.unlock()
        conn.cancel()
    }

    /// Host role only: prove which key-agreement key belongs to this identity,
    /// on the connection that asked. Answered here rather than in the session
    /// coordinator because its message loop waits on the trust prompt for up
    /// to a minute; a second device asking meanwhile would time out and take
    /// this host for one that predates the exchange. The bundle holds public
    /// keys only, so answering before the trust gate reveals nothing secret.
    private func answerHostKeyRequest(_ request: HostKeyRequestMessage, envelope: SignalingEnvelope, on conn: NWConnection) {
        let isAcceptedConnection = lock.withLock { conn !== clientConnection }
        guard isAcceptedConnection, envelope.sender.role == .client else { return }
        guard let bundle = makeHostKeyBundle(nonce: request.nonce),
              let signed = try? signMessageIfNeeded(VersionedSignalingMessage(envelope: SignalingEnvelope(
                  protocolVersion: RemoteDesktopConstants.protocolVersion,
                  sessionID: envelope.sessionID,
                  sender: localPeer ?? SignalingPeer(id: UUID(), role: .host),
                  recipient: envelope.sender,
                  event: .hostKeyBundle(bundle)
              ))),
              let data = try? coder.encode(signed) else {
            logger.warning("Could not answer a host key request")
            note(.error, "Could not send this Mac's identity to a device that asked for it")
            return
        }
        note(.info, "Sent this Mac's identity to a device that asked for it", metadata: ["protocol": "\(envelope.protocolVersion)"])
        let hardTimeout: TimeInterval? = lock.withLock {
            guard pendingServerConnection === conn else { return nil }
            let wasAlreadyExtended = parkedConnectionAskedForKey
            parkedConnectionAskedForKey = true
            return wasAlreadyExtended ? nil : parkedConnectionKeyExchangeTimeout
        }
        if let hardTimeout {
            DispatchQueue.global().asyncAfter(deadline: .now() + hardTimeout) { [weak self] in
                self?.dropParkedConnectionAfterHardCeiling(conn)
            }
        }
        conn.send(content: Self.lengthPrefixed(data), completion: .contentProcessed { _ in })
    }

    /// Internal (not private) so the bundle this host hands out is unit-testable.
    func makeHostKeyBundle(nonce: Data) -> SignedHostKeyBundle? {
        guard let identityService else { return nil }
        return SessionTokenSealing.makeKeyBundle(signingKey: identityService.privateKey, nonce: nonce)
    }

    // MARK: - Stop

    public func stopListening() {
        lock.lock()
        let l = listener
        let tls = tlsListener
        let sc = serverConnection
        let parked = pendingServerConnection
        pendingServerConnection = nil
        listener = nil
        tlsListener = nil
        _tlsListeningPort = nil
        serverConnection = nil
        _isListening = false
        _isConnected = false
        lock.unlock()
        sc?.cancel()
        parked?.cancel()
        l?.cancel()
        tls?.cancel()
        messageContinuation?.finish()
    }

    public func disconnect() {
        lock.lock()
        let cc = clientConnection
        let cont = messageContinuation
        clientConnection = nil
        _isConnected = false
        lock.unlock()
        cc?.cancel()
        // Finish the message stream so the client-side signalingListenTask exits
        // immediately without having to wait for cooperative task cancellation.
        // On the host side, stopListening() is always called before disconnect(),
        // so this finish() is a safe no-op there (the continuation is already nil).
        cont?.finish()
    }

    /// Cancel the current accepted (server) or outgoing (client) connection without
    /// stopping the listener or finishing the message stream.  Use this on the host
    /// side when a negotiation fails and the host wants to go back to awaitingClient
    /// while keeping the listener active.
    public func dropCurrentConnection() {
        lock.lock()
        let sc = serverConnection
        let cc = clientConnection
        let parked = pendingServerConnection
        pendingServerConnection = nil
        serverConnection = nil
        clientConnection = nil
        _isConnected = false
        lock.unlock()
        sc?.cancel()
        cc?.cancel()
        parked?.cancel()
    }

    public var isConnected: Bool {
        lock.withLock { _isConnected }
    }

    /// Internal (not private) so the replay-window behavior is unit-testable.
    func shouldAcceptMessage(_ message: VersionedSignalingMessage) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        // Retain seen IDs for window + skew: an envelope stamped up to
        // `clockSkewAllowanceSeconds` in the future is still accepted for that
        // long after its ID would otherwise have been pruned, so pruning at
        // `replayWindowSeconds` alone left a replay gap for future-dated IDs.
        let oldestAllowed = now.addingTimeInterval(-(replayWindowSeconds + clockSkewAllowanceSeconds))
        seenEnvelopeIDs = seenEnvelopeIDs.filter { $0.value >= oldestAllowed }
        // Entries still inside the window are never evicted: dropping one let its envelope be
        // replayed. A cap bounds memory instead, and past it new envelopes are refused until old
        // ones age out (fail closed).
        guard seenEnvelopeIDs.count < Self.maxReplayCacheEntries else { return false }

        let envelope = message.envelope
        if seenEnvelopeIDs[envelope.id] != nil {
            return false
        }
        let age = now.timeIntervalSince(envelope.sentAt)
        if age > replayWindowSeconds || age < -clockSkewAllowanceSeconds {
            return false
        }

        seenEnvelopeIDs[envelope.id] = now
        return true
    }

    private func signMessageIfNeeded(_ message: VersionedSignalingMessage) throws -> VersionedSignalingMessage {
        guard enforceSignedMessages else { return message }
        guard let identityService else {
            throw SignalingError.missingSigningIdentity
        }
        var signed = message
        // Ensure the claimed sender fingerprint always matches the key
        // actually used for signing, even if callers pass stale identity data.
        signed.envelope.sender.publicKeyFingerprint = identityService.fingerprint
        signed.senderPublicKey = identityService.publicKeyData
        signed.signature = try identityService.sign(try signed.unsignedPayloadData())
        return signed
    }

    func verifySignalingMessage(_ message: VersionedSignalingMessage) -> Bool {
        guard enforceSignedMessages else { return true }
        guard let senderPublicKey = message.senderPublicKey,
              let signature = message.signature else {
            return false
        }
        if let claimedFingerprint = message.envelope.sender.publicKeyFingerprint,
           !claimedFingerprint.isEmpty {
            let derivedFingerprint = CryptoIdentityService.fingerprint(of: senderPublicKey)
            guard claimedFingerprint == derivedFingerprint else {
                return false
            }
        }
        guard let unsigned = try? message.unsignedPayloadData() else {
            return false
        }
        return CryptoIdentityService.verify(signature: signature, data: unsigned, publicKeyData: senderPublicKey)
    }

    // MARK: - Error

    public enum SignalingError: Error, LocalizedError {
        case listenerFailed
        case connectionFailed
        case notConnected
        case encodingFailed
        case tlsConfigurationInvalid
        case missingSigningIdentity
        /// The other side only speaks a newer protocol than this app.
        case newerAppRequired

        public var errorDescription: String? {
            switch self {
            case .listenerFailed: return "Signaling listener failed to start."
            case .connectionFailed: return "Signaling connection failed."
            case .notConnected: return "Signaling not connected."
            case .encodingFailed: return "Failed to encode signaling message."
            case .tlsConfigurationInvalid: return "TLS is required but no valid PIN was configured."
            case .missingSigningIdentity: return "Signed signaling is enabled but no identity key is configured."
            case .newerAppRequired: return "This app is too old for the other device. Update it, then try again."
            }
        }
    }
}

// MARK: - SignalingServiceProtocol

extension BonjourSignalingService: SessionCoordinatorSignaling {
    public func startAdvertising(host: HostIdentity) async throws {
        // Advertising is handled by BonjourHostDiscoveryAdvertiser.
        // This method is a no-op here — the signaling listener is started separately.
    }

    public func stopAdvertising() async {
        stopListening()
    }

    public func send(_ message: VersionedSignalingMessage) async throws {
        let signed = try signMessageIfNeeded(message)
        let data = try coder.encode(signed)
        try await sendRaw(data)
    }

    public func receiveMessages() -> AsyncThrowingStream<VersionedSignalingMessage, Error> {
        AsyncThrowingStream { continuation in
            self.lock.lock()
            self.messageContinuation = continuation
            let buffered = self.pendingMessages
            self.pendingMessages = []
            self.lock.unlock()
            // Deliver anything that arrived before this consumer subscribed (the pre-subscription
            // window), so a fast peer's offer/answer isn't lost.
            for message in buffered {
                continuation.yield(message)
            }
            continuation.onTermination = { [weak self] _ in
                self?.lock.lock()
                self?.messageContinuation = nil
                self?.lock.unlock()
            }
        }
    }

    public func sendSignalingMessage(_ message: VersionedSignalingMessage) async throws {
        try await send(message)
    }

    public func incomingSignalingMessages() -> AsyncThrowingStream<VersionedSignalingMessage, Error> {
        receiveMessages()
    }

    public func sendHello(_ message: HelloMessage, to host: HostIdentity) async throws {
        let envelope = SignalingEnvelope(
            protocolVersion: RemoteDesktopConstants.protocolVersion,
            sessionID: nil,
            sender: SignalingPeer(id: UUID(), role: .client),
            event: .offer(SessionOfferMessage(sessionID: UUID(), sdp: "", qualityPreset: .balanced))
        )
        // Hello is not a standard signaling event — encode as a raw message
        // For now, we skip the hello and go straight to offer/answer
        _ = envelope
        logger.info("Hello to host (no-op in LAN signaling)")
    }

    public func sendOffer(_ message: SessionOfferMessage, to host: HostIdentity) async throws {
        let envelope = SignalingEnvelope(
            protocolVersion: RemoteDesktopConstants.protocolVersion,
            sessionID: message.sessionID,
            sender: localPeer ?? SignalingPeer(id: UUID(), role: .client),
            event: .offer(message)
        )
        try await send(VersionedSignalingMessage(envelope: envelope))
    }

    public func sendAnswer(_ message: SessionAnswerMessage, to client: ClientIdentity) async throws {
        let envelope = SignalingEnvelope(
            protocolVersion: RemoteDesktopConstants.protocolVersion,
            sessionID: message.sessionID,
            sender: localPeer ?? SignalingPeer(id: UUID(), role: .host),
            event: .answer(message)
        )
        try await send(VersionedSignalingMessage(envelope: envelope))
    }

    public func sendCandidate(_ message: ICECandidateMessage) async throws {
        let envelope = SignalingEnvelope(
            protocolVersion: RemoteDesktopConstants.protocolVersion,
            sessionID: message.sessionID,
            sender: localPeer ?? SignalingPeer(id: UUID(), role: .host),
            event: .iceCandidate(message)
        )
        try await send(VersionedSignalingMessage(envelope: envelope))
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
#endif
