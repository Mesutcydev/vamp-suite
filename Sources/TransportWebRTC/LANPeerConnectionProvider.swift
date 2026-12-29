#if canImport(Network)
import Foundation
import Network
import Security
import SharedUtilities
import os

public protocol LANTransportSecurityConfigurable: AnyObject {
    func configureTransportSecurity(sessionTokenHex: String?)
}

/// Peer connection providers that need the resolved remote host before preparing a session.
public protocol RemoteHostConfigurable: AnyObject {
    func setRemoteHost(_ host: String?)
}

// MARK: - LAN Session Descriptor (used as SDP payload)

/// JSON-encoded descriptor exchanged via the signaling layer in place of real SDP.
/// The host includes its data port so the client knows where to connect.
struct LANSessionDescriptor: Codable, Sendable {
    var dataPort: UInt16?
    var sessionID: String
    var channels: [String]
    /// Maps channel label → tag byte so both peers use matching tags.
    var channelTags: [String: UInt8]?

    func encoded() -> String {
        let data = try? JSONEncoder().encode(self)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func decoded(from sdp: String) -> LANSessionDescriptor? {
        guard let data = sdp.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(LANSessionDescriptor.self, from: data)
    }
}

// MARK: - Provider

/// Creates `LANPeerConnection` instances for LAN peer-to-peer communication
/// using Network.framework. Set `remoteHost` before preparing a client session.
public final class LANPeerConnectionProvider: PeerConnectionProviding, LANTransportSecurityConfigurable, RemoteHostConfigurable, @unchecked Sendable {
    private let lock = NSLock()
    private var _remoteHost: String?
    private var _sessionTokenHex: String?
    private var _useFixedDataPort: Bool = false
    /// When true, the host listener uses a fixed well-known port
    /// (RemoteDesktopConstants.defaultDataPort) instead of a random one.
    /// This makes port-forwarding feasible for remote (non-LAN) access.
    public var useFixedDataPort: Bool {
        get { lock.withLock { _useFixedDataPort } }
        set { lock.withLock { _useFixedDataPort = newValue } }
    }

    public init() {}

    /// Set the resolved host address (IP/hostname) for client-mode connections.
    public func setRemoteHost(_ host: String?) {
        lock.withLock { _remoteHost = host }
    }

    public var remoteHost: String? {
        lock.withLock { _remoteHost }
    }

    public func configureTransportSecurity(sessionTokenHex: String?) {
        lock.withLock { _sessionTokenHex = sessionTokenHex }
    }

    public func makePeerConnection(
        configuration: WebRTCConfiguration,
        delegate: any PeerConnectionDelegate
    ) throws -> any PeerConnectionProtocol {
        let state = lock.withLock { (_remoteHost, _sessionTokenHex, _useFixedDataPort) }
        return LANPeerConnection(
            remoteHost: state.0,
            fixedDataPort: state.2 ? RemoteDesktopConstants.defaultDataPort : nil,
            sessionTokenHex: state.1,
            delegate: delegate
        )
    }
}

// MARK: - Peer Connection

/// Network.framework–based peer connection for LAN streaming.
///
/// - Host mode: starts an `NWListener` on a random port. The port is
///   communicated to the client via the SDP answer.
/// - Client mode: connects to the host's data port (from the SDP answer)
///   combined with the `remoteHost` IP provided via the provider.
///
/// Data channels are multiplexed over the single TCP connection using a
/// simple frame format: `[1-byte channelTag][4-byte big-endian length][payload]`.
public final class LANPeerConnection: LANTransportSecurityConfigurable, TransportReliabilityReporting, BinaryHotPathTransporting, @unchecked Sendable {
    private static let maxPendingAcceptedConnections = 4
    private static let reservedHotPathTags: Set<UInt8> = Set(BinaryHotPathTag.allCases.map(\.rawValue))

    private let lock = NSLock()
    private weak var delegate: (any PeerConnectionDelegate)?
    private let remoteHost: String?
    private let fixedDataPort: UInt16?
    private var sessionTokenHex: String?
    private let logger = Logger(subsystem: "com.remotedesktop.transport", category: "LANPeerConn")

    // Networking
    private var listener: NWListener?
    private var connection: NWConnection?
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectToken = UUID()
    /// Bounded set of accepted sockets currently completing their TLS-PSK handshake.
    /// Each candidate gets a short handshake timeout so unauthenticated TCP clients can
    /// neither evict a healthy session nor abort an in-flight legitimate handshake.
    private var pendingAcceptedConnections: [ObjectIdentifier: NWConnection] = [:]
    private var pendingHandshakeTimers: [ObjectIdentifier: DispatchWorkItem] = [:]
    var pendingHandshakeTimeout: TimeInterval = 5.0
    private var binaryHotPathHandler: (@Sendable (BinaryHotPathTag, Data) -> Void)?
    private var listenerPort: UInt16?
    private var pendingRemoteEndpoint: (host: String, port: UInt16)?
    private var connectAttempt: Int = 0
    private var isClosed = false

    public var isReliableOrderedTransport: Bool { true }

    // State
    private var _connectionState: PeerConnectionState = .new
    private var _iceConnectionState: ICEConnectionState = .new
    private var _iceGatheringState: ICEGatheringState = .complete // LAN: no ICE needed
    private var _localDesc: SessionDescription?
    private var _remoteDesc: SessionDescription?

    // Channels
    private var channels: [String: LANDataChannel] = [:]
    private var channelsByTag: [UInt8: LANDataChannel] = [:]
    private var nextChannelTag: UInt8 = 0

    init(remoteHost: String?, fixedDataPort: UInt16? = nil, sessionTokenHex: String? = nil, delegate: any PeerConnectionDelegate) {
        self.remoteHost = remoteHost
        self.fixedDataPort = fixedDataPort
        self.sessionTokenHex = sessionTokenHex
        self.delegate = delegate
    }

    public func configureTransportSecurity(sessionTokenHex: String?) {
        lock.withLock { self.sessionTokenHex = sessionTokenHex }
    }

    deinit {
        reconnectWorkItem?.cancel()
        listener?.cancel()
        pendingHandshakeTimers.values.forEach { $0.cancel() }
        pendingAcceptedConnections.values.forEach { $0.cancel() }
        connection?.cancel()
    }

    public func sendBinaryHotPathFrame(tag: BinaryHotPathTag, payload: Data) -> Bool {
        sendFramedData(channelTag: tag.rawValue, payload: payload, completion: { _ in })
    }

    public func setBinaryHotPathHandler(_ handler: (@Sendable (BinaryHotPathTag, Data) -> Void)?) {
        lock.withLock { binaryHotPathHandler = handler }
    }

    // MARK: - Multiplexing

    private static let frameHeaderSize = 5

    fileprivate func sendFramedData(
        channelTag: UInt8,
        payload: Data,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> Bool {
        guard let conn = lock.withLock({ connection }),
              conn.state == .ready else { return false }
        var header = Data(capacity: Self.frameHeaderSize)
        header.append(channelTag)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { header.append(contentsOf: $0) }
        var frame = header
        frame.append(payload)
        conn.send(content: frame, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.logger.error("Send error: \(error.localizedDescription)")
            }
            completion(error)
        })
        return true
    }

    private func startReceiving() {
        guard let conn = lock.withLock({ connection }) else { return }
        receiveFrame(on: conn)
    }

    private func receiveFrame(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: Self.frameHeaderSize, maximumLength: Self.frameHeaderSize) { [weak self] headerData, _, isComplete, error in
            guard let self else { return }
            guard let headerData, headerData.count == Self.frameHeaderSize else {
                if let error {
                    if !self.isCancellationError(error) { self.handleConnectionError(error, from: conn) }
                } else if isComplete {
                    // The peer closed cleanly. Network.framework reports that here and not
                    // through the state handler, so the session used to look connected (a
                    // frozen picture) until a liveness watchdog fired 12–30 s later.
                    // Cancelling routes it through the normal closed/retry handling.
                    self.logger.info("Peer closed the data connection")
                    conn.cancel()
                }
                return
            }
            let tag = headerData[headerData.startIndex]
            let lenBytes = headerData.subdata(in: (headerData.startIndex + 1)..<(headerData.startIndex + 5))
            var lenBE: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &lenBE) { lenBytes.copyBytes(to: $0) }
            let payloadLen = Int(UInt32(bigEndian: lenBE))

            // Guard against corrupted/malicious length fields (max 16 MB per frame).
            guard payloadLen >= 0, payloadLen <= 16_777_216 else {
                self.logger.error("Received invalid frame payload length: \(payloadLen)")
                self.handleConnectionError(nil, from: conn)
                // The stream can't be re-framed after this. Close it so the normal
                // closed/retry handling runs instead of leaving a live socket nobody reads.
                conn.cancel()
                return
            }

            if payloadLen == 0 {
                self.dispatchFrame(tag: tag, payload: Data())
                if isComplete {
                    self.logger.info("Peer closed the data connection")
                    conn.cancel()
                    return
                }
                self.receiveFrame(on: conn)
                return
            }

            conn.receive(minimumIncompleteLength: payloadLen, maximumLength: payloadLen) { [weak self] payloadData, _, isComplete, error in
                guard let self else { return }
                if let error {
                    if !self.isCancellationError(error) {
                        self.handleConnectionError(error, from: conn)
                    }
                    conn.cancel()
                    return
                }
                guard let payloadData, payloadData.count == payloadLen else {
                    self.logger.warning(
                        "Truncated frame payload on data connection (expected=\(payloadLen), got=\(payloadData?.count ?? 0))"
                    )
                    self.handleConnectionError(nil, from: conn)
                    conn.cancel()
                    return
                }
                self.dispatchFrame(tag: tag, payload: payloadData)
                if isComplete {
                    self.logger.info("Peer closed the data connection")
                    conn.cancel()
                    return
                }
                self.receiveFrame(on: conn)
            }
        }
    }

    private func dispatchFrame(tag: UInt8, payload: Data) {
        if let hotPathTag = BinaryHotPathTag(rawValue: tag) {
            let handler = lock.withLock { binaryHotPathHandler }
            if let handler {
                handler(hotPathTag, payload)
                return
            }
        }
        lock.lock()
        if let channel = channelsByTag[tag] {
            lock.unlock()
            channel.receiveData(payload)
        } else {
            // Auto-discover known channels from remote peer (client side), but never map
            // unrecognized tags onto "video" or overwrite an existing channel label.
            let resolvedLabel: String?
            if let hotPathTag = BinaryHotPathTag(rawValue: tag) {
                resolvedLabel = hotPathTag.channelLabel
            } else if tag == 0 {
                resolvedLabel = "control"
            } else if tag == 1 {
                resolvedLabel = "video"
            } else {
                resolvedLabel = nil
            }
            guard let label = resolvedLabel, channels[label] == nil else {
                lock.unlock()
                logger.warning("Dropping LAN frame with unrecognized or conflicting channel tag \(tag)")
                return
            }
            let channel = LANDataChannel(label: label, channelTag: tag, connection: self)
            channels[label] = channel
            channelsByTag[tag] = channel
            let del = delegate
            lock.unlock()
            channel.transitionState(.open)
            del?.peerConnection(self, didOpenDataChannel: channel)
            channel.receiveData(payload)
        }
    }

    private func handleConnectionError(_ error: Error?, from conn: NWConnection? = nil) {
        if let conn, lock.withLock({ self.connection !== conn }) {
            return
        }
        logger.error("Connection error: \(error?.localizedDescription ?? "unknown")")
        transitionState(.failed)
    }

    private func isCancellationError(_ error: Error) -> Bool {
        if let nwError = error as? NWError, case .posix(let code) = nwError {
            return code == .ECANCELED
        }
        return "\(error)".lowercased().contains("cancel")
    }

    // MARK: - State

    private func transitionState(_ newState: PeerConnectionState) {
        lock.lock()
        _connectionState = newState
        let del = delegate
        lock.unlock()
        del?.peerConnection(self, didChangeConnectionState: newState)

        // Map to ICE state
        let iceState: ICEConnectionState
        switch newState {
        case .new: iceState = .new
        case .connecting: iceState = .checking
        case .connected: iceState = .connected
        case .disconnected: iceState = .disconnected
        case .failed: iceState = .failed
        case .closed: iceState = .closed
        }
        lock.lock()
        _iceConnectionState = iceState
        lock.unlock()
        del?.peerConnection(self, didChangeICEConnectionState: iceState)
    }

    // MARK: - TCP Parameters

    /// TCP parameters with kernel keepalive enabled so half-open connections
    /// (AP roam, NAT table timeout, peer power loss) surface as `.failed`
    /// within ~15 s instead of sitting in `.ready` indefinitely.
    private static let tlsPSKIdentity = Data("vamp-data-channel-v1".utf8)
    // 0x00AD is TLS_RSA_PSK_WITH_AES_256_GCM_SHA384. Appending it only adds a candidate: with it
    // alone a loopback test negotiated TLS_PSK_WITH_AES_128_GCM_SHA256 (0x00A8), which has no forward
    // secrecy.
    private static let tlsPSKCiphersuite = tls_ciphersuite_t(rawValue: UInt16(0x00AD))
    /// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256. The key is the per-session token, so with a plain
    /// PSK suite anyone who later learns the token (see SessionTokenSealing) can read a recorded
    /// session. This suite mixes a fresh ECDHE secret into the keys, so the recording stays closed.
    /// It is chosen only when both ends offer it: against a peer that does not (an older app, or the
    /// Linux host) the handshake falls back to 0x00A8 exactly as before, which a loopback matrix of
    /// every pairing of these settings confirmed. Network.framework implements no DHE-PSK GCM suite
    /// (0x00AA, 0x00AB), so this is the forward-secret option available.
    static let tlsPSKForwardSecretSuite = tls_ciphersuite_t(rawValue: UInt16(0xCCAC))

    static func makeTCPParameters(sessionTokenHex: String?) throws -> NWParameters {
        guard let sessionTokenHex,
              let token = tokenFromHex(sessionTokenHex),
              token.count == 32 else {
            throw WebRTCSessionError.invalidState("A valid session token is required for the encrypted data transport.")
        }
        let tcp = NWProtocolTCP.Options()
        // Pointer moves and key presses are tiny packets. Nagle would hold each one until the
        // previous packet was acknowledged, adding up to a round trip to every input event.
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 2
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let psk = token.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = tlsPSKIdentity.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, psk as __DispatchData, identity as __DispatchData)
        // Prefer forward-secret ECDHE-PSK (0xCCAC) ahead of legacy RSA-PSK (0x00AD).
        if let tlsPSKForwardSecretSuite {
            sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tlsPSKForwardSecretSuite)
        }
        if let tlsPSKCiphersuite {
            sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tlsPSKCiphersuite)
        }
        sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, true)
        let params = NWParameters(tls: tls, tcp: tcp)
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true
        return params
    }

    private static func tokenFromHex(_ hex: String) -> Data? {
        guard hex.count == 64, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var result = Data(capacity: 32)
        var index = hex.startIndex
        while index < hex.endIndex {
            guard let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
                  let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            result.append(byte)
            index = next
        }
        return result
    }

    // MARK: - Host: Listener

    /// A fixed-port listener can briefly remain bound after `cancel()` while
    /// Network.framework finishes tearing down its socket on the listener queue.
    /// Fast session renegotiation creates the replacement peer immediately, so
    /// retry only this transient bind failure instead of rejecting the reconnect.
    private static let fixedPortBindRetryDelays: [UInt64] = [
        100_000_000,
        200_000_000,
        400_000_000,
        800_000_000,
        1_200_000_000,
        1_500_000_000,
        2_000_000_000
    ]

    private static func isAddressAlreadyInUse(_ error: Error) -> Bool {
        guard let nwError = error as? NWError,
              case .posix(let code) = nwError else { return false }
        return code == .EADDRINUSE
    }

    private func startListener() async throws -> UInt16 {
        var retryIndex = 0

        while true {
            do {
                return try await startListenerAttempt()
            } catch {
                guard fixedDataPort != nil,
                      Self.isAddressAlreadyInUse(error),
                      retryIndex < Self.fixedPortBindRetryDelays.count else {
                    if error is NWError {
                        throw WebRTCSessionError.peerConnectionFailed(
                            "Listener bind failed: \(error.localizedDescription)"
                        )
                    }
                    throw error
                }

                let delay = Self.fixedPortBindRetryDelays[retryIndex]
                retryIndex += 1
                logger.warning(
                    "Fixed data port is still being released; retrying listener bind (attempt \(retryIndex + 1))"
                )
                try await Task.sleep(nanoseconds: delay)
            }
        }
    }

    private func startListenerAttempt() async throws -> UInt16 {
        let params = try Self.makeTCPParameters(sessionTokenHex: lock.withLock { sessionTokenHex })
        let l: NWListener
        if let fixedPort = fixedDataPort, let nwPort = NWEndpoint.Port(rawValue: fixedPort) {
            l = try NWListener(using: params, on: nwPort)
        } else {
            l = try NWListener(using: params)
        }
        l.newConnectionHandler = { [weak self] newConn in
            guard let self else { return }
            self.acceptConnection(newConn)
        }
        // .userInitiated so the data-port accept handler keeps running while the host app is
        // backgrounded and the Mac is locked/idle (see the same fix on the signaling listener).
        let listenerQueue = DispatchQueue(label: "com.remotedesktop.data.listener", qos: .userInitiated)
        lock.withLock { listener = l }

        // Await the listener reaching .ready (port assigned) or .failed, instead of polling
        // `listenerPort` for 500ms. The old spin-wait timed out under load and — worse — reported
        // the same misleading "Listener port not assigned" when the real cause was a bind failure
        // (.failed never sets the port). Now a bind failure surfaces its real error immediately,
        // a slow-but-valid bind is awaited, and a stuck listener fails after a 10s fail-safe.
        // One-shot guard: the continuation must resume exactly once across .ready/.failed/timeout.
        let resumeState = OSAllocatedUnfairLock(initialState: false)
        let claim: @Sendable () -> Bool = {
            resumeState.withLock { alreadyResumed in
                if alreadyResumed { return false }
                alreadyResumed = true
                return true
            }
        }
        let port: UInt16
        do {
            port = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
                let timeout = DispatchWorkItem {
                    if claim() {
                        cont.resume(throwing: WebRTCSessionError.peerConnectionFailed("Listener didn't become ready within 10s"))
                    }
                }
                listenerQueue.asyncAfter(deadline: .now() + 10, execute: timeout)
                l.stateUpdateHandler = { [weak self, weak l] state in
                    switch state {
                    case .ready:
                        guard let rawPort = l?.port?.rawValue else { return }
                        if claim() {
                            timeout.cancel()
                            self?.logger.info("LAN listener ready on port \(rawPort)")
                            cont.resume(returning: rawPort)
                        }
                    case .failed(let error):
                        self?.logger.error("LAN listener failed: \(error.localizedDescription)")
                        if claim() {
                            timeout.cancel()
                            // Preserve NWError so fixed-port EADDRINUSE can be identified
                            // and retried by startListener(). Other failures still pass
                            // through unchanged to the session coordinator.
                            cont.resume(throwing: error)
                        } else {
                            // Failed after it had already come up → tear the session down.
                            self?.transitionState(.failed)
                        }
                    case .cancelled:
                        if claim() {
                            timeout.cancel()
                            cont.resume(throwing: WebRTCSessionError.peerConnectionFailed("Listener cancelled before ready"))
                        }
                    default:
                        break
                    }
                }
                l.start(queue: listenerQueue)
            }
        } catch {
            lock.withLock {
                if listener === l {
                    listener = nil
                    listenerPort = nil
                }
            }
            l.stateUpdateHandler = nil
            l.cancel()
            throw error
        }
        // Defensive validation before publishing the successfully assigned port.
        guard port > 0 else {
            l.cancel()
            throw WebRTCSessionError.peerConnectionFailed("Listener returned an invalid port")
        }
        lock.withLock { listenerPort = port }
        return port
    }

    private func acceptConnection(_ newConn: NWConnection) {
        let connID = ObjectIdentifier(newConn)
        let acceptedQueue = DispatchQueue(label: "com.remotedesktop.data.accepted", qos: .userInitiated)
        let timeoutWorkItem = DispatchWorkItem { [weak self, weak newConn] in
            guard let self, let newConn else { return }
            let timedOut = self.lock.withLock { () -> Bool in
                self.pendingHandshakeTimers.removeValue(forKey: connID)
                return self.pendingAcceptedConnections.removeValue(forKey: connID) != nil
            }
            if timedOut {
                self.logger.warning("Dropping unauthenticated data-channel candidate after handshake timeout")
                newConn.cancel()
            }
        }

        let (admitted, handshakeTimeout) = lock.withLock { () -> (Bool, TimeInterval) in
            guard !isClosed, pendingAcceptedConnections.count < Self.maxPendingAcceptedConnections else {
                return (false, 0)
            }
            pendingAcceptedConnections[connID] = newConn
            pendingHandshakeTimers[connID] = timeoutWorkItem
            return (true, pendingHandshakeTimeout)
        }

        guard admitted else {
            logger.warning("Rejecting excess concurrent data-channel handshake candidate")
            newConn.cancel()
            return
        }

        acceptedQueue.asyncAfter(deadline: .now() + handshakeTimeout, execute: timeoutWorkItem)

        newConn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let (promoted, timer, previousConnection) = self.lock.withLock { () -> (Bool, DispatchWorkItem?, NWConnection?) in
                    let timer = self.pendingHandshakeTimers.removeValue(forKey: connID)
                    guard !self.isClosed, self.pendingAcceptedConnections.removeValue(forKey: connID) != nil else {
                        return (false, timer, nil)
                    }
                    let previous = self.connection
                    self.connection = newConn
                    return (true, timer, previous)
                }
                timer?.cancel()
                guard promoted else {
                    newConn.cancel()
                    return
                }
                // A reconnect that completed the authenticated TLS handshake
                // may now replace a stale ready socket. Authentication happens
                // first; supersession happens second.
                previousConnection?.cancel()
                self.transitionState(.connected)
                self.onConnectionEstablished()
            case .failed(let error):
                let (wasPending, isActive, timer) = self.lock.withLock { () -> (Bool, Bool, DispatchWorkItem?) in
                    let timer = self.pendingHandshakeTimers.removeValue(forKey: connID)
                    let wasPending = self.pendingAcceptedConnections.removeValue(forKey: connID) != nil
                    let isActive = self.connection === newConn
                    if isActive {
                        self.connection = nil
                    }
                    return (wasPending, isActive, timer)
                }
                timer?.cancel()
                if isActive {
                    self.logger.error("Accepted active connection failed: \(error.localizedDescription)")
                    self.transitionState(.failed)
                } else if wasPending {
                    // Never tear down or fail the session when an unauthenticated
                    // candidate fails TLS before `.ready`.
                    self.logger.warning("Ignoring failed unauthenticated data-channel candidate: \(error.localizedDescription)")
                }
                // Always cancel the failed connection so Network.framework releases its handler and socket.
                newConn.cancel()
            case .cancelled:
                let (isActive, timer) = self.lock.withLock { () -> (Bool, DispatchWorkItem?) in
                    let timer = self.pendingHandshakeTimers.removeValue(forKey: connID)
                    self.pendingAcceptedConnections.removeValue(forKey: connID)
                    let isActive = self.connection === newConn
                    if isActive {
                        self.connection = nil
                    }
                    return (isActive, timer)
                }
                timer?.cancel()
                // Only transition to `.closed` if the authenticated active connection closed;
                // never close the session when an unauthenticated candidate cancels before `.ready`.
                if isActive {
                    self.transitionState(.closed)
                }
            default:
                break
            }
        }
        newConn.viabilityUpdateHandler = { [weak self] viable in
            self?.logger.warning("Accepted data connection viability changed: \(viable ? "viable" : "NOT viable")")
        }
        // Keep the accepted data connection responsive while backgrounded/locked (see listener above).
        newConn.start(queue: acceptedQueue)
    }

    // MARK: - Client: Connect

    private func connectToHost(host: String, port: UInt16) {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        let pendingReconnect = reconnectWorkItem
        reconnectWorkItem = nil
        reconnectToken = UUID()
        pendingRemoteEndpoint = (host, port)
        connectAttempt += 1
        let attempt = connectAttempt
        lock.unlock()
        pendingReconnect?.cancel()

        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            logger.error("Client connect skipped due to invalid port \(port)")
            transitionState(.failed)
            return
        }
        logger.info("Client data connect attempt \(attempt) to \(host):\(port)")
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: endpointPort)
        let params: NWParameters
        do {
            params = try Self.makeTCPParameters(sessionTokenHex: lock.withLock { sessionTokenHex })
        } catch {
            logger.error("Client data transport security setup failed: \(error.localizedDescription)")
            transitionState(.failed)
            return
        }
        let conn = NWConnection(to: endpoint, using: params)
        let (closedWhilePreparing, previousConnection) = lock.withLock { () -> (Bool, NWConnection?) in
            guard !isClosed else { return (true, nil) }
            let previous = connection
            connection = conn
            return (false, previous)
        }
        if closedWhilePreparing {
            conn.cancel()
            return
        }
        previousConnection?.cancel()

        transitionState(.connecting)

        // Use a serial queue so state callbacks are serialised
        let connQueue = DispatchQueue(label: "com.remotedesktop.data.connect", qos: .userInteractive)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let (isCurrent, pendingWork) = self.lock.withLock { () -> (Bool, DispatchWorkItem?) in
                    guard !self.isClosed, self.connection === conn else { return (false, nil) }
                    self.connectAttempt = 0
                    let work = self.reconnectWorkItem
                    self.reconnectWorkItem = nil
                    self.reconnectToken = UUID()
                    return (true, work)
                }
                pendingWork?.cancel()
                guard isCurrent else {
                    conn.cancel()
                    return
                }
                self.transitionState(.connected)
                self.onConnectionEstablished()
            case .failed(let error):
                self.logger.error("Client connect failed: \(error.localizedDescription)")
                let wasCurrent = self.lock.withLock { () -> Bool in
                    guard self.connection === conn else { return false }
                    self.connection = nil
                    return true
                }
                if wasCurrent {
                    self.transitionState(.failed)
                    self.scheduleReconnectIfNeeded()
                }
                conn.cancel()
            case .waiting(let error):
                // On LAN with peer-to-peer, .waiting is a normal transient
                // state before .ready.  Just log it — the connection will
                // either transition to .ready or .failed on its own.
                self.logger.info("Data connection waiting: \(error.localizedDescription)")
            case .cancelled:
                let wasCurrent = self.lock.withLock { () -> Bool in
                    guard self.connection === conn else { return false }
                    self.connection = nil
                    return true
                }
                if wasCurrent {
                    self.transitionState(.closed)
                    self.scheduleReconnectIfNeeded()
                }
            default:
                break
            }
        }
        conn.viabilityUpdateHandler = { [weak self] viable in
            self?.logger.warning("Client data connection viability changed: \(viable ? "viable" : "NOT viable")")
        }
        conn.start(queue: connQueue)
    }

    private func scheduleReconnectIfNeeded() {
        var previousWorkItem: DispatchWorkItem?
        var nextSchedule: (delay: Double, item: DispatchWorkItem)?

        lock.lock()
        if !isClosed, connection == nil, let target = pendingRemoteEndpoint, connectAttempt < 6 {
            // Bumped from 3 → 6 attempts. With exponential backoff this is a
            // ~16-second budget total, which comfortably rides through brief
            // Wi-Fi flaps without giving up on the session.
            let delays: [Double] = [0.5, 1.0, 2.0, 4.0, 8.0]
            let delay = delays[min(connectAttempt, delays.count - 1)]
            let host = target.host
            let port = target.port
            let token = UUID()
            previousWorkItem = reconnectWorkItem
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let shouldConnect = self.lock.withLock { () -> Bool in
                    guard !self.isClosed, self.reconnectToken == token else { return false }
                    self.reconnectWorkItem = nil
                    return true
                }
                guard shouldConnect else { return }
                self.connectToHost(host: host, port: port)
            }
            reconnectToken = token
            reconnectWorkItem = workItem
            nextSchedule = (delay, workItem)
        }
        lock.unlock()

        previousWorkItem?.cancel()
        if let nextSchedule {
            DispatchQueue.global().asyncAfter(deadline: .now() + nextSchedule.delay, execute: nextSchedule.item)
        }
    }

    private func onConnectionEstablished() {
        // Transition existing channels to open
        lock.lock()
        let existingChannels = Array(channels.values)
        lock.unlock()
        for channel in existingChannels {
            channel.transitionState(.open)
        }
        startReceiving()
    }

    /// Call with `lock` held. Allocates the next non-reserved channel tag.
    private func allocateNextChannelTagLocked() -> UInt8 {
        while Self.reservedHotPathTags.contains(nextChannelTag) || channelsByTag[nextChannelTag] != nil {
            if nextChannelTag == UInt8.max { break }
            nextChannelTag += 1
        }
        let assigned = nextChannelTag
        if nextChannelTag < UInt8.max {
            nextChannelTag += 1
        }
        return assigned
    }

    private func ensureChannelsFromRemote(_ labels: [String], tagMap: [String: UInt8]?) -> ([LANDataChannel], (any PeerConnectionDelegate)?) {
        lock.lock()
        for label in labels {
            if channels[label] == nil {
                let tag: UInt8
                if let mapped = tagMap?[label] {
                    tag = mapped
                } else if let hotPath = BinaryHotPathTag(channelLabel: label) {
                    tag = hotPath.rawValue
                } else {
                    tag = allocateNextChannelTagLocked()
                }
                let channel = LANDataChannel(label: label, channelTag: tag, connection: self)
                channels[label] = channel
                channelsByTag[tag] = channel
                // Ensure nextChannelTag stays above any mapped tag without overflowing UInt8
                if !Self.reservedHotPathTags.contains(tag), tag >= nextChannelTag {
                    nextChannelTag = tag < UInt8.max ? tag + 1 : UInt8.max
                }
            }
        }
        let snapshot = (Array(channels.values), delegate)
        lock.unlock()
        return snapshot
    }
}

// MARK: - PeerConnectionProtocol

extension LANPeerConnection: PeerConnectionProtocol {
    public var localDescription: SessionDescription? {
        lock.withLock { _localDesc }
    }

    public var remoteDescription: SessionDescription? {
        lock.withLock { _remoteDesc }
    }

    public var connectionState: PeerConnectionState {
        lock.withLock { _connectionState }
    }

    public var iceConnectionState: ICEConnectionState {
        lock.withLock { _iceConnectionState }
    }

    public var iceGatheringState: ICEGatheringState {
        lock.withLock { _iceGatheringState }
    }

    public func createOffer(constraints: MediaConstraints?) async throws -> SessionDescription {
        let (channelLabels, tagMap) = lock.withLock {
            (Array(channels.keys), Dictionary(uniqueKeysWithValues: channels.map { ($0.key, $0.value.channelTag) }))
        }
        let desc = LANSessionDescriptor(
            dataPort: nil,
            sessionID: UUID().uuidString,
            channels: channelLabels,
            channelTags: tagMap
        )
        let sdp = SessionDescription(type: .offer, sdp: desc.encoded())
        return sdp
    }

    public func createAnswer(constraints: MediaConstraints?) async throws -> SessionDescription {
        let port = try await startListener()
        let (channelLabels, tagMap) = lock.withLock {
            (Array(channels.keys), Dictionary(uniqueKeysWithValues: channels.map { ($0.key, $0.value.channelTag) }))
        }
        let desc = LANSessionDescriptor(
            dataPort: port,
            sessionID: UUID().uuidString,
            channels: channelLabels,
            channelTags: tagMap
        )
        let sdp = SessionDescription(type: .answer, sdp: desc.encoded())
        return sdp
    }

    public func setLocalDescription(_ sdp: SessionDescription) async throws {
        lock.withLock { _localDesc = sdp }
    }

    public func setRemoteDescription(_ sdp: SessionDescription) async throws {
        lock.withLock { _remoteDesc = sdp }

        // Client: when receiving the answer, connect to the host's data port
        if sdp.type == .answer, let desc = LANSessionDescriptor.decoded(from: sdp.sdp) {
            if let port = desc.dataPort, let host = remoteHost {
                logger.info("Applying remote answer for data endpoint \(host):\(port)")
                // Pre-create channels from the answer's channel list, using matching tags
                let channelSnapshot = ensureChannelsFromRemote(desc.channels, tagMap: desc.channelTags)
                // Report channels to delegate
                for channel in channelSnapshot.0 {
                    channelSnapshot.1?.peerConnection(self, didOpenDataChannel: channel)
                }
                connectToHost(host: host, port: port)
            } else {
                logger.error("Remote answer missing connect target. host=\(self.remoteHost ?? "nil"), dataPort=\(desc.dataPort?.description ?? "nil")")
            }
        }
    }

    public func addICECandidate(_ candidate: ICECandidate) async throws {
        // No-op for LAN connections — no ICE needed
    }

    public func createDataChannel(_ config: DataChannelConfiguration) -> (any DataChannelProtocol)? {
        lock.lock()
        let tag = BinaryHotPathTag(channelLabel: config.label)?.rawValue ?? allocateNextChannelTagLocked()
        let channel = LANDataChannel(label: config.label, channelTag: tag, connection: self)
        channels[config.label] = channel
        channelsByTag[tag] = channel
        lock.unlock()
        return channel
    }

    public func addVideoTrack(_ track: any VideoTrackProtocol) {
        // Video is sent via the data channel, not a media track
    }

    public func removeVideoTrack(_ track: any VideoTrackProtocol) {
        // No-op
    }

    public func close() {
        lock.lock()
        isClosed = true
        let conn = connection
        let pendingReconnect = reconnectWorkItem
        reconnectWorkItem = nil
        reconnectToken = UUID()
        let pending = Array(pendingAcceptedConnections.values)
        let timers = Array(pendingHandshakeTimers.values)
        let l = listener
        connection = nil
        pendingAcceptedConnections.removeAll()
        pendingHandshakeTimers.removeAll()
        binaryHotPathHandler = nil
        listener = nil
        pendingRemoteEndpoint = nil
        connectAttempt = 0
        let chs = Array(channels.values)
        channels.removeAll()
        channelsByTag.removeAll()
        lock.unlock()

        pendingReconnect?.cancel()
        for timer in timers { timer.cancel() }
        for ch in chs { ch.transitionState(.closed) }
        for p in pending { p.cancel() }
        conn?.cancel()
        l?.cancel()
        transitionState(.closed)
    }
}

// MARK: - Data Channel

/// Logical data channel multiplexed over a `LANPeerConnection`'s TCP connection.
public final class LANDataChannel: @unchecked Sendable {
    private static let maxPendingInboundFrames = 128
    private static let maxPendingInboundBytes = 8 * 1024 * 1024

    public let label: String
    let channelTag: UInt8
    private weak var connection: LANPeerConnection?
    private let lock = NSLock()
    private var _readyState: DataChannelState = .connecting
    private var _bufferedAmount: UInt64 = 0
    private weak var _delegate: (any DataChannelDelegate)?
    private var pendingInboundPayloads: [Data] = []
    private var pendingInboundBytes = 0
    private var isDrainingPending = false

    init(label: String, channelTag: UInt8, connection: LANPeerConnection) {
        self.label = label
        self.channelTag = channelTag
        self.connection = connection
    }

    func transitionState(_ newState: DataChannelState) {
        lock.lock()
        _readyState = newState
        let del = _delegate
        lock.unlock()
        del?.dataChannel(self, didChangeState: newState)
    }

    func receiveData(_ data: Data) {
        lock.lock()
        if _delegate == nil || isDrainingPending {
            if pendingInboundPayloads.count < Self.maxPendingInboundFrames,
               pendingInboundBytes + data.count <= Self.maxPendingInboundBytes {
                pendingInboundPayloads.append(data)
                pendingInboundBytes += data.count
            }
            lock.unlock()
            return
        }
        let del = _delegate
        lock.unlock()
        del?.dataChannel(self, didReceiveData: data)
    }
}

extension LANDataChannel: DataChannelProtocol {
    public var readyState: DataChannelState {
        lock.withLock { _readyState }
    }

    public var bufferedAmount: UInt64 {
        lock.withLock { _bufferedAmount }
    }

    public func send(_ data: Data) -> Bool {
        let framedByteCount = UInt64(data.count + 5)
        lock.withLock { _bufferedAmount &+= framedByteCount }
        guard let connection,
              connection.sendFramedData(
                channelTag: channelTag,
                payload: data,
                completion: { [weak self] _ in
                    guard let self else { return }
                    self.lock.withLock {
                        self._bufferedAmount = self._bufferedAmount >= framedByteCount
                            ? self._bufferedAmount - framedByteCount
                            : 0
                    }
                }
              ) else {
            lock.withLock {
                _bufferedAmount = _bufferedAmount >= framedByteCount
                    ? _bufferedAmount - framedByteCount
                    : 0
            }
            return false
        }
        return true
    }

    public func close() {
        lock.lock()
        pendingInboundPayloads.removeAll()
        pendingInboundBytes = 0
        isDrainingPending = false
        lock.unlock()
        transitionState(.closed)
    }

    public func setDelegate(_ delegate: any DataChannelDelegate) {
        lock.lock()
        _delegate = delegate
        if isDrainingPending || pendingInboundPayloads.isEmpty {
            lock.unlock()
            return
        }
        isDrainingPending = true
        lock.unlock()

        while true {
            lock.lock()
            guard !pendingInboundPayloads.isEmpty else {
                isDrainingPending = false
                lock.unlock()
                return
            }
            let batch = pendingInboundPayloads
            pendingInboundPayloads.removeAll(keepingCapacity: false)
            pendingInboundBytes = 0
            let currentDelegate = _delegate
            lock.unlock()
            if let currentDelegate {
                for payload in batch {
                    currentDelegate.dataChannel(self, didReceiveData: payload)
                }
            }
        }
    }
}
#endif
