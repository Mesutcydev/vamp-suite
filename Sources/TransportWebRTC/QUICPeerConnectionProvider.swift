#if canImport(Network)
import Foundation
import Network
import Security
import SharedUtilities
import os

// MARK: - QUIC Session Descriptor

/// Backward-compatible JSON descriptor exchanged via signaling for Vamp Wire v2 QUIC sessions.
/// Includes `dataPort` and `channelTags` matching `LANSessionDescriptor` so v1 TCP peers and
/// fallback clients can parse or gracefully decline QUIC without breaking negotiation.
public struct QUICSessionDescriptor: Codable, Sendable, Hashable {
    public static let quicProtocolName = "quic"
    public static let tcpFallbackProtocolName = "tcp"

    public var dataPort: UInt16?
    public var quicPort: UInt16?
    public var transportProtocol: String
    public var sessionID: String
    public var channels: [String]
    public var channelTags: [String: UInt8]?
    public var supportsDatagrams: Bool
    public var supportsZeroRTT: Bool
    public var alpn: String

    public init(
        dataPort: UInt16? = nil,
        quicPort: UInt16? = nil,
        transportProtocol: String = QUICSessionDescriptor.quicProtocolName,
        sessionID: String,
        channels: [String],
        channelTags: [String: UInt8]? = nil,
        supportsDatagrams: Bool = true,
        supportsZeroRTT: Bool = true,
        alpn: String = QUICPeerConnection.alpnProtocol
    ) {
        self.dataPort = dataPort
        self.quicPort = quicPort
        self.transportProtocol = transportProtocol
        self.sessionID = sessionID
        self.channels = channels
        self.channelTags = channelTags
        self.supportsDatagrams = supportsDatagrams
        self.supportsZeroRTT = supportsZeroRTT
        self.alpn = alpn
    }

    public func encoded() -> String {
        let data = try? JSONEncoder().encode(self)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    public static func decoded(from sdp: String) -> QUICSessionDescriptor? {
        guard let data = sdp.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(QUICSessionDescriptor.self, from: data)
    }

    public var isQUICCapable: Bool {
        transportProtocol == Self.quicProtocolName && quicPort != nil
    }
}

// MARK: - QUIC Peer Connection Provider

/// Native `Network.framework` `NWProtocolQUIC` peer connection provider (TLS 1.3 + 0-RTT
/// resumption + independent streams & datagrams) with a safe TCP fallback contract.
///
/// By default `preferQUIC` is `false` until capability negotiation confirms both peers
/// support QUIC; when `preferQUIC == false` (or when a remote answer carries a v1 TCP
/// descriptor with no `quicPort`), connections fall back seamlessly to `LANPeerConnection`.
@available(macOS 13.0, iOS 16.0, *)
public final class QUICPeerConnectionProvider: PeerConnectionProviding, LANTransportSecurityConfigurable, RemoteHostConfigurable, @unchecked Sendable {
    private let lock = NSLock()
    private var _remoteHost: String?
    private var _sessionTokenHex: String?
    private var _preferQUIC: Bool = false
    private var _enableDatagrams: Bool = true
    private var _allowZeroRTT: Bool = true
    private var _localIdentity: sec_identity_t?
    private let fallbackProvider: LANPeerConnectionProvider

    /// When true, the host listener binds a fixed port instead of an ephemeral port.
    public var useFixedDataPort: Bool {
        get { fallbackProvider.useFixedDataPort }
        set { fallbackProvider.useFixedDataPort = newValue }
    }

    /// Optional fixed QUIC UDP port (defaults to ephemeral when nil).
    public var fixedQUICPort: UInt16?

    public init(fallbackProvider: LANPeerConnectionProvider = LANPeerConnectionProvider()) {
        self.fallbackProvider = fallbackProvider
    }

    public func setRemoteHost(_ host: String?) {
        lock.withLock { _remoteHost = host }
        fallbackProvider.setRemoteHost(host)
    }

    public var remoteHost: String? {
        lock.withLock { _remoteHost }
    }

    public func configureTransportSecurity(sessionTokenHex: String?) {
        lock.withLock { _sessionTokenHex = sessionTokenHex }
        fallbackProvider.configureTransportSecurity(sessionTokenHex: sessionTokenHex)
    }

    /// Configure an optional TLS 1.3 `sec_identity_t` for QUIC server/mutual authentication.
    public func configureLocalIdentity(_ identity: sec_identity_t?) {
        lock.withLock { _localIdentity = identity }
    }

    /// Enable or disable QUIC after peer capability negotiation.
    /// When `false`, `makePeerConnection` returns a v1 TCP `LANPeerConnection`.
    public var preferQUIC: Bool {
        get { lock.withLock { _preferQUIC } }
        set { lock.withLock { _preferQUIC = newValue } }
    }

    /// When `true`, video and low-latency audio can use QUIC datagrams (unreliable, zero HoL blocking).
    public var enableDatagrams: Bool {
        get { lock.withLock { _enableDatagrams } }
        set { lock.withLock { _enableDatagrams = newValue } }
    }

    /// Enables TLS 1.3 session tickets / resumption for 0-RTT fast reconnect.
    public var allowZeroRTT: Bool {
        get { lock.withLock { _allowZeroRTT } }
        set { lock.withLock { _allowZeroRTT = newValue } }
    }

    public func makePeerConnection(
        configuration: WebRTCConfiguration,
        delegate: any PeerConnectionDelegate
    ) throws -> any PeerConnectionProtocol {
        let state = lock.withLock {
            (_remoteHost, _sessionTokenHex, _preferQUIC, _enableDatagrams, _allowZeroRTT, _localIdentity)
        }
        guard state.2 else {
            return try fallbackProvider.makePeerConnection(configuration: configuration, delegate: delegate)
        }
        return QUICPeerConnection(
            remoteHost: state.0,
            fixedQUICPort: fixedQUICPort,
            sessionTokenHex: state.1,
            enableDatagrams: state.3,
            allowZeroRTT: state.4,
            localIdentity: state.5,
            fallbackProvider: fallbackProvider,
            fallbackConfiguration: configuration,
            delegate: delegate
        )
    }
}

// MARK: - QUIC Peer Connection

/// Network.framework `NWProtocolQUIC` peer connection implementing `PeerConnectionProtocol`.
///
/// - **Independent streams**: control channel (`0x00`), input (`0x05`), and file chunks (`0x06`)
///   each travel over independent QUIC bidirectional streams without head-of-line blocking from video.
/// - **Datagrams**: video (`0x01`) and audio (`0x04`) use QUIC datagrams when `enableDatagrams == true`,
///   or independent QUIC streams when `enableDatagrams == false`.
/// - **Safe TCP fallback**: if `setRemoteDescription` receives a v1 `LANSessionDescriptor` without
///   `quicPort` (peer did not negotiate QUIC), the connection transparently delegates to
///   `LANPeerConnection` so v1 interoperability is preserved.
@available(macOS 13.0, iOS 16.0, *)
public final class QUICPeerConnection: PeerConnectionProtocol, LANTransportSecurityConfigurable, TransportReliabilityReporting, BinaryHotPathTransporting, @unchecked Sendable {
    public static let alpnProtocol = "vamp-wire-v2"
    private static let tlsPSKIdentity = Data("vamp-quic-v2".utf8)
    private static let maxPendingAcceptedGroups = 4
    private static let frameHeaderSize = 5
    private static let maxFramePayloadBytes = 16_777_216
    private static let reservedHotPathTags: Set<UInt8> = Set(BinaryHotPathTag.allCases.map(\.rawValue))

    private let lock = NSLock()
    private weak var delegate: (any PeerConnectionDelegate)?
    private let remoteHost: String?
    private let fixedQUICPort: UInt16?
    private var sessionTokenHex: String?
    private let enableDatagrams: Bool
    private let allowZeroRTT: Bool
    private let localIdentity: sec_identity_t?
    private let fallbackProvider: LANPeerConnectionProvider
    private let fallbackConfiguration: WebRTCConfiguration
    private let logger = Logger(subsystem: "com.remotedesktop.transport", category: "QUICPeerConn")

    // Active QUIC transport state
    private var listener: NWListener?
    private var connectionGroup: NWConnectionGroup?
    private var pendingGroups: [ObjectIdentifier: NWConnectionGroup] = [:]
    private var pendingGroupTimers: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var streamsByTag: [UInt8: NWConnection] = [:]
    private var datagramConnection: NWConnection?
    private var listenerPort: UInt16?
    private var isClosed = false
    var pendingHandshakeTimeout: TimeInterval = 5.0

    // Transparent TCP fallback when remote peer answers with a v1 descriptor
    private var activeTCPFallback: (any PeerConnectionProtocol)?

    // PeerConnectionProtocol state
    private var _connectionState: PeerConnectionState = .new
    private var _iceConnectionState: ICEConnectionState = .new
    private let _iceGatheringState: ICEGatheringState = .complete
    private var _localDesc: SessionDescription?
    private var _remoteDesc: SessionDescription?

    // Logical data channels
    private var channels: [String: QUICDataChannel] = [:]
    private var channelsByTag: [UInt8: QUICDataChannel] = [:]
    private var nextChannelTag: UInt8 = 0
    private var binaryHotPathHandler: (@Sendable (BinaryHotPathTag, Data) -> Void)?

    public var isReliableOrderedTransport: Bool {
        if let fallback = lock.withLock({ activeTCPFallback }) as? TransportReliabilityReporting {
            return fallback.isReliableOrderedTransport
        }
        return !enableDatagrams
    }

    init(
        remoteHost: String?,
        fixedQUICPort: UInt16?,
        sessionTokenHex: String?,
        enableDatagrams: Bool,
        allowZeroRTT: Bool,
        localIdentity: sec_identity_t?,
        fallbackProvider: LANPeerConnectionProvider,
        fallbackConfiguration: WebRTCConfiguration,
        delegate: any PeerConnectionDelegate
    ) {
        self.remoteHost = remoteHost
        self.fixedQUICPort = fixedQUICPort
        self.sessionTokenHex = sessionTokenHex
        self.enableDatagrams = enableDatagrams
        self.allowZeroRTT = allowZeroRTT
        self.localIdentity = localIdentity
        self.fallbackProvider = fallbackProvider
        self.fallbackConfiguration = fallbackConfiguration
        self.delegate = delegate
    }

    deinit {
        listener?.cancel()
        pendingGroupTimers.values.forEach { $0.cancel() }
        pendingGroups.values.forEach { $0.cancel() }
        streamsByTag.values.forEach { $0.cancel() }
        datagramConnection?.cancel()
        connectionGroup?.cancel()
        activeTCPFallback?.close()
    }

    public func configureTransportSecurity(sessionTokenHex: String?) {
        let fallback = lock.withLock { () -> (any PeerConnectionProtocol)? in
            self.sessionTokenHex = sessionTokenHex
            return activeTCPFallback
        }
        (fallback as? LANTransportSecurityConfigurable)?.configureTransportSecurity(sessionTokenHex: sessionTokenHex)
    }

    // MARK: - QUIC Parameters (TLS 1.3 + 0-RTT + Streams/Datagrams)

    public static func makeQUICParameters(
        sessionTokenHex: String?,
        localIdentity: sec_identity_t? = nil,
        allowZeroRTT: Bool = true,
        isDatagram: Bool = false
    ) throws -> NWParameters {
        guard let sessionTokenHex,
              let token = DataChannelEnvelope.tokenFromHex(sessionTokenHex),
              token.count == 32 else {
            throw WebRTCSessionError.invalidState("A valid 32-byte session token is required for QUIC transport.")
        }

        let quicOptions = NWProtocolQUIC.Options(alpn: [alpnProtocol])
        quicOptions.direction = .bidirectional
        quicOptions.isDatagram = isDatagram
        quicOptions.idleTimeout = 15_000
        quicOptions.initialMaxData = 16 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalLocal = 4 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalRemote = 4 * 1024 * 1024
        quicOptions.initialMaxStreamsBidirectional = 16
        quicOptions.initialMaxStreamsUnidirectional = 8

        let secOptions = quicOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(secOptions, allowZeroRTT)
        sec_protocol_options_set_tls_resumption_enabled(secOptions, allowZeroRTT)
        if let localIdentity {
            sec_protocol_options_set_local_identity(secOptions, localIdentity)
        }
        let psk = token.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = tlsPSKIdentity.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(secOptions, psk as __DispatchData, identity as __DispatchData)
        sec_protocol_options_set_peer_authentication_required(secOptions, true)

        let params = NWParameters(quic: quicOptions)
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true
        return params
    }

    private static func makeStreamOptions(isDatagram: Bool) -> NWProtocolQUIC.Options {
        let options = NWProtocolQUIC.Options(alpn: [alpnProtocol])
        options.direction = .bidirectional
        options.isDatagram = isDatagram
        return options
    }

    // MARK: - BinaryHotPathTransporting

    public func sendBinaryHotPathFrame(tag: BinaryHotPathTag, payload: Data) -> Bool {
        if let fallback = lock.withLock({ activeTCPFallback }) as? BinaryHotPathTransporting {
            return fallback.sendBinaryHotPathFrame(tag: tag, payload: payload)
        }
        let useDatagram = (tag == .audio) && enableDatagrams
        return sendFramedData(channelTag: tag.rawValue, payload: payload, preferDatagram: useDatagram, completion: { _ in })
    }

    public func setBinaryHotPathHandler(_ handler: (@Sendable (BinaryHotPathTag, Data) -> Void)?) {
        let fallback = lock.withLock { () -> (any PeerConnectionProtocol)? in
            binaryHotPathHandler = handler
            return activeTCPFallback
        }
        (fallback as? BinaryHotPathTransporting)?.setBinaryHotPathHandler(handler)
    }

    // MARK: - PeerConnectionProtocol

    public var localDescription: SessionDescription? {
        if let fallback = lock.withLock({ activeTCPFallback }) { return fallback.localDescription }
        return lock.withLock { _localDesc }
    }

    public var remoteDescription: SessionDescription? {
        if let fallback = lock.withLock({ activeTCPFallback }) { return fallback.remoteDescription }
        return lock.withLock { _remoteDesc }
    }

    public var connectionState: PeerConnectionState {
        if let fallback = lock.withLock({ activeTCPFallback }) { return fallback.connectionState }
        return lock.withLock { _connectionState }
    }

    public var iceConnectionState: ICEConnectionState {
        if let fallback = lock.withLock({ activeTCPFallback }) { return fallback.iceConnectionState }
        return lock.withLock { _iceConnectionState }
    }

    public var iceGatheringState: ICEGatheringState {
        if let fallback = lock.withLock({ activeTCPFallback }) { return fallback.iceGatheringState }
        return _iceGatheringState
    }

    public func createOffer(constraints: MediaConstraints?) async throws -> SessionDescription {
        let (channelLabels, tagMap) = lock.withLock {
            (Array(channels.keys), Dictionary(uniqueKeysWithValues: channels.map { ($0.key, $0.value.channelTag) }))
        }
        let desc = QUICSessionDescriptor(
            dataPort: nil,
            quicPort: nil,
            transportProtocol: QUICSessionDescriptor.quicProtocolName,
            sessionID: UUID().uuidString,
            channels: channelLabels,
            channelTags: tagMap,
            supportsDatagrams: enableDatagrams,
            supportsZeroRTT: allowZeroRTT
        )
        return SessionDescription(type: .offer, sdp: desc.encoded())
    }

    public func createAnswer(constraints: MediaConstraints?) async throws -> SessionDescription {
        let port = try await startQUICListener()
        let (channelLabels, tagMap) = lock.withLock {
            (Array(channels.keys), Dictionary(uniqueKeysWithValues: channels.map { ($0.key, $0.value.channelTag) }))
        }
        let desc = QUICSessionDescriptor(
            dataPort: nil,
            quicPort: port,
            transportProtocol: QUICSessionDescriptor.quicProtocolName,
            sessionID: UUID().uuidString,
            channels: channelLabels,
            channelTags: tagMap,
            supportsDatagrams: enableDatagrams,
            supportsZeroRTT: allowZeroRTT
        )
        return SessionDescription(type: .answer, sdp: desc.encoded())
    }

    public func setLocalDescription(_ sdp: SessionDescription) async throws {
        lock.withLock { _localDesc = sdp }
        if let fallback = lock.withLock({ activeTCPFallback }) {
            try await fallback.setLocalDescription(sdp)
        }
    }

    public func setRemoteDescription(_ sdp: SessionDescription) async throws {
        lock.withLock { _remoteDesc = sdp }

        guard sdp.type == .answer else { return }

        // If the remote peer answered with a QUIC descriptor carrying `quicPort`, connect via QUIC.
        if let quicDesc = QUICSessionDescriptor.decoded(from: sdp.sdp),
           quicDesc.isQUICCapable,
           let quicPort = quicDesc.quicPort,
           let host = remoteHost {
            let snapshot = ensureChannelsFromRemote(quicDesc.channels, tagMap: quicDesc.channelTags)
            for channel in snapshot.0 {
                snapshot.1?.peerConnection(self, didOpenDataChannel: channel)
            }
            connectQUICGroup(host: host, port: quicPort)
            return
        }

        // Safe TCP fallback: the remote peer is v1 (or declined QUIC) and returned a TCP descriptor.
        if let lanDesc = LANSessionDescriptor.decoded(from: sdp.sdp), lanDesc.dataPort != nil {
            logger.info("Remote answer does not advertise QUIC; falling back safely to v1 TCP transport")
            try await activateTCPFallback(remoteAnswer: sdp)
            return
        }

        logger.error("Remote answer missing both QUIC and TCP endpoints")
        transitionState(.failed)
    }

    public func addICECandidate(_ candidate: ICECandidate) async throws {
        if let fallback = lock.withLock({ activeTCPFallback }) {
            try await fallback.addICECandidate(candidate)
        }
    }

    public func createDataChannel(_ config: DataChannelConfiguration) -> (any DataChannelProtocol)? {
        if let fallback = lock.withLock({ activeTCPFallback }) {
            return fallback.createDataChannel(config)
        }
        lock.lock()
        let tag = BinaryHotPathTag(channelLabel: config.label)?.rawValue ?? allocateNextChannelTagLocked()
        let preferDatagram = enableDatagrams && (config.label == "video" || !config.isOrdered)
        let channel = QUICDataChannel(
            label: config.label,
            channelTag: tag,
            preferDatagram: preferDatagram,
            connection: self
        )
        channels[config.label] = channel
        channelsByTag[tag] = channel
        lock.unlock()
        return channel
    }

    public func addVideoTrack(_ track: any VideoTrackProtocol) {}
    public func removeVideoTrack(_ track: any VideoTrackProtocol) {}

    public func close() {
        lock.lock()
        isClosed = true
        let l = listener
        let group = connectionGroup
        let pending = Array(pendingGroups.values)
        let timers = Array(pendingGroupTimers.values)
        let streams = Array(streamsByTag.values)
        let dgram = datagramConnection
        let chs = Array(channels.values)
        let fallback = activeTCPFallback
        listener = nil
        connectionGroup = nil
        pendingGroups.removeAll()
        pendingGroupTimers.removeAll()
        streamsByTag.removeAll()
        datagramConnection = nil
        channels.removeAll()
        channelsByTag.removeAll()
        binaryHotPathHandler = nil
        activeTCPFallback = nil
        lock.unlock()

        for timer in timers { timer.cancel() }
        for ch in chs { ch.transitionState(.closed) }
        for stream in streams { stream.cancel() }
        dgram?.cancel()
        for p in pending { p.cancel() }
        group?.cancel()
        l?.cancel()
        fallback?.close()
        transitionState(.closed)
    }

    // MARK: - Safe TCP Fallback Activation

    private func activateTCPFallback(remoteAnswer: SessionDescription) async throws {
        guard let del = lock.withLock({ delegate }) else {
            throw WebRTCSessionError.invalidState("Delegate unavailable for TCP fallback")
        }
        let (token, localDesc, hotPathHandler) = lock.withLock {
            (sessionTokenHex, _localDesc, binaryHotPathHandler)
        }
        fallbackProvider.setRemoteHost(remoteHost)
        fallbackProvider.configureTransportSecurity(sessionTokenHex: token)
        let tcpPeer = try fallbackProvider.makePeerConnection(
            configuration: fallbackConfiguration,
            delegate: del
        )
        (tcpPeer as? BinaryHotPathTransporting)?.setBinaryHotPathHandler(hotPathHandler)
        lock.withLock { activeTCPFallback = tcpPeer }
        if let localDesc {
            try await tcpPeer.setLocalDescription(localDesc)
        }
        try await tcpPeer.setRemoteDescription(remoteAnswer)
    }

    // MARK: - Host: QUIC Listener

    private func startQUICListener() async throws -> UInt16 {
        let token = lock.withLock { sessionTokenHex }
        let params = try Self.makeQUICParameters(
            sessionTokenHex: token,
            localIdentity: localIdentity,
            allowZeroRTT: allowZeroRTT,
            isDatagram: false
        )
        let l: NWListener
        if let fixedPort = fixedQUICPort, let nwPort = NWEndpoint.Port(rawValue: fixedPort) {
            l = try NWListener(using: params, on: nwPort)
        } else {
            l = try NWListener(using: params)
        }
        l.newConnectionGroupHandler = { [weak self] group in
            self?.acceptConnectionGroup(group)
        }
        let queue = DispatchQueue(label: "com.remotedesktop.quic.listener", qos: .userInitiated)
        lock.withLock { listener = l }

        let resumeGate = OSAllocatedUnfairLock(initialState: false)
        let claim: @Sendable () -> Bool = {
            resumeGate.withLock { done in
                if done { return false }
                done = true
                return true
            }
        }
        let port: UInt16
        do {
            port = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
                let timeout = DispatchWorkItem {
                    if claim() {
                        cont.resume(throwing: WebRTCSessionError.peerConnectionFailed("QUIC listener timed out"))
                    }
                }
                queue.asyncAfter(deadline: .now() + 10, execute: timeout)
                l.stateUpdateHandler = { [weak self, weak l] state in
                    switch state {
                    case .ready:
                        guard let rawPort = l?.port?.rawValue else { return }
                        if claim() {
                            timeout.cancel()
                            self?.logger.info("QUIC listener ready on UDP port \(rawPort)")
                            cont.resume(returning: rawPort)
                        }
                    case .failed(let error):
                        self?.logger.error("QUIC listener failed: \(error.localizedDescription)")
                        if claim() {
                            timeout.cancel()
                            cont.resume(throwing: error)
                        } else {
                            self?.transitionState(.failed)
                        }
                    case .cancelled:
                        if claim() {
                            timeout.cancel()
                            cont.resume(throwing: WebRTCSessionError.peerConnectionFailed("QUIC listener cancelled"))
                        }
                    default:
                        break
                    }
                }
                l.start(queue: queue)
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
        lock.withLock { listenerPort = port }
        return port
    }

    private func acceptConnectionGroup(_ group: NWConnectionGroup) {
        let groupID = ObjectIdentifier(group)
        let queue = DispatchQueue(label: "com.remotedesktop.quic.accepted", qos: .userInitiated)
        let timeoutWorkItem = DispatchWorkItem { [weak self, weak group] in
            guard let self, let group else { return }
            let timedOut = self.lock.withLock { () -> Bool in
                self.pendingGroupTimers.removeValue(forKey: groupID)
                return self.pendingGroups.removeValue(forKey: groupID) != nil
            }
            if timedOut {
                self.logger.warning("Dropping unauthenticated QUIC candidate after handshake timeout")
                group.cancel()
            }
        }

        let (admitted, timeout) = lock.withLock { () -> (Bool, TimeInterval) in
            guard !isClosed, pendingGroups.count < Self.maxPendingAcceptedGroups else {
                return (false, 0)
            }
            pendingGroups[groupID] = group
            pendingGroupTimers[groupID] = timeoutWorkItem
            return (true, pendingHandshakeTimeout)
        }
        guard admitted else {
            group.cancel()
            return
        }
        queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWorkItem)

        group.newConnectionHandler = { [weak self] stream in
            self?.handleIncomingStream(stream, on: group)
        }
        group.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let (promoted, timer, previousGroup) = self.lock.withLock { () -> (Bool, DispatchWorkItem?, NWConnectionGroup?) in
                    let timer = self.pendingGroupTimers.removeValue(forKey: groupID)
                    guard !self.isClosed, self.pendingGroups.removeValue(forKey: groupID) != nil else {
                        return (false, timer, nil)
                    }
                    let previous = self.connectionGroup
                    self.connectionGroup = group
                    return (true, timer, previous)
                }
                timer?.cancel()
                guard promoted else {
                    group.cancel()
                    return
                }
                previousGroup?.cancel()
                self.onGroupEstablished(group)
            case .failed(let error):
                let (wasPending, isActive, timer) = self.lock.withLock { () -> (Bool, Bool, DispatchWorkItem?) in
                    let timer = self.pendingGroupTimers.removeValue(forKey: groupID)
                    let wasPending = self.pendingGroups.removeValue(forKey: groupID) != nil
                    let isActive = self.connectionGroup === group
                    if isActive { self.connectionGroup = nil }
                    return (wasPending, isActive, timer)
                }
                timer?.cancel()
                if isActive {
                    self.logger.error("Active QUIC group failed: \(error.localizedDescription)")
                    self.transitionState(.failed)
                } else if wasPending {
                    self.logger.warning("Ignoring failed unauthenticated QUIC candidate: \(error.localizedDescription)")
                }
                group.cancel()
            case .cancelled:
                let (isActive, timer) = self.lock.withLock { () -> (Bool, DispatchWorkItem?) in
                    let timer = self.pendingGroupTimers.removeValue(forKey: groupID)
                    self.pendingGroups.removeValue(forKey: groupID)
                    let isActive = self.connectionGroup === group
                    if isActive { self.connectionGroup = nil }
                    return (isActive, timer)
                }
                timer?.cancel()
                if isActive {
                    self.transitionState(.closed)
                }
            default:
                break
            }
        }
        group.start(queue: queue)
    }

    // MARK: - Client: QUIC Multiplex Group Connect

    private func connectQUICGroup(host: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            transitionState(.failed)
            return
        }
        let token = lock.withLock { sessionTokenHex }
        let params: NWParameters
        do {
            params = try Self.makeQUICParameters(
                sessionTokenHex: token,
                localIdentity: localIdentity,
                allowZeroRTT: allowZeroRTT,
                isDatagram: false
            )
        } catch {
            logger.error("QUIC client parameter setup failed: \(error.localizedDescription)")
            transitionState(.failed)
            return
        }

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let descriptor = NWMultiplexGroup(to: endpoint)
        let group = NWConnectionGroup(with: descriptor, using: params)
        lock.withLock { connectionGroup = group }
        transitionState(.connecting)

        let queue = DispatchQueue(label: "com.remotedesktop.quic.client", qos: .userInteractive)
        group.newConnectionHandler = { [weak self] stream in
            self?.handleIncomingStream(stream, on: group)
        }
        group.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onGroupEstablished(group)
            case .failed(let error):
                self.logger.error("QUIC client group failed: \(error.localizedDescription)")
                if self.lock.withLock({ self.connectionGroup === group }) {
                    self.transitionState(.failed)
                }
                group.cancel()
            case .cancelled:
                if self.lock.withLock({ self.connectionGroup === group }) {
                    self.transitionState(.closed)
                }
            default:
                break
            }
        }
        group.start(queue: queue)
    }

    private func onGroupEstablished(_ group: NWConnectionGroup) {
        if enableDatagrams {
            let dgramOptions = Self.makeStreamOptions(isDatagram: true)
            if let dgramConn = NWConnection(from: group, using: dgramOptions) {
                lock.withLock { datagramConnection = dgramConn }
                let dgramQueue = DispatchQueue(label: "com.remotedesktop.quic.datagram", qos: .userInteractive)
                dgramConn.start(queue: dgramQueue)
                receiveDatagrams(on: dgramConn)
            }
        }

        let existingChannels = lock.withLock { Array(channels.values) }
        transitionState(.connected)
        for ch in existingChannels {
            ch.transitionState(.open)
        }
    }

    // MARK: - Independent Streams & Datagrams Framing

    fileprivate func sendFramedData(
        channelTag: UInt8,
        payload: Data,
        preferDatagram: Bool,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> Bool {
        var frame = Data(capacity: Self.frameHeaderSize + payload.count)
        frame.append(channelTag)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
        frame.append(payload)

        if preferDatagram, enableDatagrams,
           let dgramConn = lock.withLock({ datagramConnection }),
           dgramConn.state == .ready,
           frame.count <= VideoFrameData.defaultDatagramFragmentBytes {
            dgramConn.send(content: frame, completion: .contentProcessed { error in
                completion(error)
            })
            return true
        }

        guard let stream = ensureStream(forTag: channelTag) else {
            return false
        }
        stream.send(content: frame, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.logger.error("QUIC stream send error (tag=\(channelTag)): \(error.localizedDescription)")
            }
            completion(error)
        })
        return true
    }

    private func ensureStream(forTag tag: UInt8) -> NWConnection? {
        lock.lock()
        if let existing = streamsByTag[tag] {
            lock.unlock()
            return existing
        }
        guard let group = connectionGroup, group.state == .ready else {
            lock.unlock()
            return nil
        }
        let streamOptions = Self.makeStreamOptions(isDatagram: false)
        guard let stream = NWConnection(from: group, using: streamOptions) else {
            lock.unlock()
            return nil
        }
        streamsByTag[tag] = stream
        lock.unlock()

        let streamQueue = DispatchQueue(label: "com.remotedesktop.quic.stream.\(tag)", qos: .userInteractive)
        stream.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveStreamFrame(on: stream)
            case .failed, .cancelled:
                self.lock.withLock {
                    if self.streamsByTag[tag] === stream {
                        self.streamsByTag.removeValue(forKey: tag)
                    }
                }
            default:
                break
            }
        }
        stream.start(queue: streamQueue)
        return stream
    }

    private func handleIncomingStream(_ stream: NWConnection, on group: NWConnectionGroup) {
        let queue = DispatchQueue(label: "com.remotedesktop.quic.incoming", qos: .userInteractive)
        stream.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state {
                let isDatagramStream = (stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata) != nil
                _ = isDatagramStream
                self.receiveStreamFrame(on: stream)
            }
        }
        stream.start(queue: queue)
    }

    private func receiveDatagrams(on conn: NWConnection) {
        conn.receiveMessage { [weak self] content, _, _, error in
            guard let self else { return }
            if let content, content.count >= Self.frameHeaderSize {
                let tag = content[content.startIndex]
                let lenBytes = content[(content.startIndex + 1)..<(content.startIndex + 5)]
                var lenBE: UInt32 = 0
                _ = withUnsafeMutableBytes(of: &lenBE) { lenBytes.copyBytes(to: $0) }
                let payloadLen = Int(UInt32(bigEndian: lenBE))
                if payloadLen >= 0, content.count >= Self.frameHeaderSize + payloadLen {
                    let payload = Data(content[(content.startIndex + Self.frameHeaderSize)..<(content.startIndex + Self.frameHeaderSize + payloadLen)])
                    self.dispatchFrame(tag: tag, payload: payload)
                }
            }
            if error == nil {
                self.receiveDatagrams(on: conn)
            }
        }
    }

    private func receiveStreamFrame(on stream: NWConnection) {
        stream.receive(minimumIncompleteLength: Self.frameHeaderSize, maximumLength: Self.frameHeaderSize) { [weak self] headerData, _, isComplete, error in
            guard let self else { return }
            guard let headerData, headerData.count == Self.frameHeaderSize else {
                if error != nil || isComplete {
                    stream.cancel()
                }
                return
            }
            let tag = headerData[headerData.startIndex]
            let lenBytes = headerData.subdata(in: (headerData.startIndex + 1)..<(headerData.startIndex + 5))
            var lenBE: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &lenBE) { lenBytes.copyBytes(to: $0) }
            let payloadLen = Int(UInt32(bigEndian: lenBE))
            guard payloadLen >= 0, payloadLen <= Self.maxFramePayloadBytes else {
                self.logger.error("Invalid QUIC frame payload length: \(payloadLen)")
                stream.cancel()
                return
            }
            if payloadLen == 0 {
                self.dispatchFrame(tag: tag, payload: Data())
                self.receiveStreamFrame(on: stream)
                return
            }
            stream.receive(minimumIncompleteLength: payloadLen, maximumLength: payloadLen) { [weak self] payloadData, _, isComplete, error in
                guard let self else { return }
                if let payloadData {
                    self.dispatchFrame(tag: tag, payload: payloadData)
                }
                if error != nil || (payloadData == nil && isComplete) {
                    stream.cancel()
                    return
                }
                self.receiveStreamFrame(on: stream)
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
            let label = BinaryHotPathTag(rawValue: tag)?.channelLabel ?? (tag == 0 ? "control" : "video")
            let preferDatagram = enableDatagrams && label == "video"
            let channel = QUICDataChannel(
                label: label,
                channelTag: tag,
                preferDatagram: preferDatagram,
                connection: self
            )
            channels[label] = channel
            channelsByTag[tag] = channel
            let del = delegate
            lock.unlock()
            channel.transitionState(.open)
            del?.peerConnection(self, didOpenDataChannel: channel)
            channel.receiveData(payload)
        }
    }

    // MARK: - Helpers

    private func allocateNextChannelTagLocked() -> UInt8 {
        while Self.reservedHotPathTags.contains(nextChannelTag) || channelsByTag[nextChannelTag] != nil {
            if nextChannelTag == UInt8.max { break }
            nextChannelTag += 1
        }
        let assigned = nextChannelTag
        if nextChannelTag < UInt8.max { nextChannelTag += 1 }
        return assigned
    }

    private func ensureChannelsFromRemote(
        _ labels: [String],
        tagMap: [String: UInt8]?
    ) -> ([QUICDataChannel], (any PeerConnectionDelegate)?) {
        lock.lock()
        for label in labels where channels[label] == nil {
            let tag: UInt8
            if let mapped = tagMap?[label] {
                tag = mapped
            } else if let hotPath = BinaryHotPathTag(channelLabel: label) {
                tag = hotPath.rawValue
            } else {
                tag = allocateNextChannelTagLocked()
            }
            let preferDatagram = enableDatagrams && label == "video"
            let channel = QUICDataChannel(
                label: label,
                channelTag: tag,
                preferDatagram: preferDatagram,
                connection: self
            )
            channels[label] = channel
            channelsByTag[tag] = channel
            if !Self.reservedHotPathTags.contains(tag), tag >= nextChannelTag {
                nextChannelTag = tag < UInt8.max ? tag + 1 : UInt8.max
            }
        }
        let snapshot = (Array(channels.values), delegate)
        lock.unlock()
        return snapshot
    }

    private func transitionState(_ newState: PeerConnectionState) {
        lock.lock()
        _connectionState = newState
        let del = delegate
        lock.unlock()
        del?.peerConnection(self, didChangeConnectionState: newState)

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
}

// MARK: - QUIC Data Channel

@available(macOS 13.0, iOS 16.0, *)
public final class QUICDataChannel: DataChannelProtocol, @unchecked Sendable {
    public let label: String
    let channelTag: UInt8
    private let preferDatagram: Bool
    private weak var connection: QUICPeerConnection?
    private let lock = NSLock()
    private var _readyState: DataChannelState = .connecting
    private var _bufferedAmount: UInt64 = 0
    private weak var _delegate: (any DataChannelDelegate)?

    init(label: String, channelTag: UInt8, preferDatagram: Bool, connection: QUICPeerConnection) {
        self.label = label
        self.channelTag = channelTag
        self.preferDatagram = preferDatagram
        self.connection = connection
    }

    public var readyState: DataChannelState {
        lock.withLock { _readyState }
    }

    public var bufferedAmount: UInt64 {
        lock.withLock { _bufferedAmount }
    }

    func transitionState(_ newState: DataChannelState) {
        lock.lock()
        _readyState = newState
        let del = _delegate
        lock.unlock()
        del?.dataChannel(self, didChangeState: newState)
    }

    func receiveData(_ data: Data) {
        let del = lock.withLock { _delegate }
        del?.dataChannel(self, didReceiveData: data)
    }

    public func send(_ data: Data) -> Bool {
        let framedByteCount = UInt64(data.count + 5)
        lock.withLock { _bufferedAmount &+= framedByteCount }
        guard let connection,
              connection.sendFramedData(
                channelTag: channelTag,
                payload: data,
                preferDatagram: preferDatagram,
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
        transitionState(.closed)
    }

    public func setDelegate(_ delegate: any DataChannelDelegate) {
        lock.withLock { _delegate = delegate }
    }
}
#endif
