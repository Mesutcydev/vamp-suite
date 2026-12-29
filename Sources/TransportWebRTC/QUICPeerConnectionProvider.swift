#if canImport(Network)
import CryptoKit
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
    /// Lowercase hex SHA-256 digest of the host's ephemeral QUIC TLS 1.3 leaf certificate.
    /// Delivered inside the host's signed signaling answer and pinned by the client's TLS verifier.
    public var serverCertificateSHA256: String?

    public init(
        dataPort: UInt16? = nil,
        quicPort: UInt16? = nil,
        transportProtocol: String = QUICSessionDescriptor.quicProtocolName,
        sessionID: String,
        channels: [String],
        channelTags: [String: UInt8]? = nil,
        supportsDatagrams: Bool = false,
        supportsZeroRTT: Bool = false,
        alpn: String = QUICPeerConnection.alpnProtocol,
        serverCertificateSHA256: String? = nil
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
        self.serverCertificateSHA256 = serverCertificateSHA256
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

/// Native `Network.framework` `NWProtocolQUIC` peer connection provider (TLS 1.3 +
/// certificate-pinned ephemeral P-256 identity + independent streams & datagrams) with
/// automatic TCP fallback when UDP/QUIC is blocked or a remote peer answers v1 TCP.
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
    private var _enableDatagrams: Bool = false
    private var _allowZeroRTT: Bool = false
    private var _quicConnectTimeout: TimeInterval = 3.0
    private var _localIdentity: sec_identity_t?
    private var _localCertificateSHA256: String?
    private var _fixedQUICPort: UInt16?
    private let fallbackProvider: LANPeerConnectionProvider

    /// When true, the host listener binds a fixed port instead of an ephemeral port.
    public var useFixedDataPort: Bool {
        get { fallbackProvider.useFixedDataPort }
        set { fallbackProvider.useFixedDataPort = newValue }
    }

    /// Optional fixed QUIC UDP port (defaults to ephemeral when nil).
    public var fixedQUICPort: UInt16? {
        get { lock.withLock { _fixedQUICPort } }
        set { lock.withLock { _fixedQUICPort = newValue } }
    }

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

    /// Configure an optional TLS 1.3 `sec_identity_t` (and its leaf certificate SHA-256 hex)
    /// for QUIC server authentication. When omitted, `QUICPeerConnection` generates an ephemeral
    /// in-memory P-256 identity automatically.
    public func configureLocalIdentity(_ identity: sec_identity_t?, certificateSHA256Hex: String? = nil) {
        lock.withLock {
            _localIdentity = identity
            _localCertificateSHA256 = certificateSHA256Hex
        }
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
    /// Defaults to `false` for maximum compatibility with ephemeral session identities.
    public var allowZeroRTT: Bool {
        get { lock.withLock { _allowZeroRTT } }
        set { lock.withLock { _allowZeroRTT = newValue } }
    }

    /// Maximum time the client waits for the QUIC handshake before falling back to the
    /// advertised TCP `dataPort`.
    public var quicConnectTimeout: TimeInterval {
        get { lock.withLock { _quicConnectTimeout } }
        set { lock.withLock { _quicConnectTimeout = max(0.2, newValue) } }
    }

    public func makePeerConnection(
        configuration: WebRTCConfiguration,
        delegate: any PeerConnectionDelegate
    ) throws -> any PeerConnectionProtocol {
        let state = lock.withLock {
            (_remoteHost, _sessionTokenHex, _preferQUIC, _enableDatagrams, _allowZeroRTT, _localIdentity, _localCertificateSHA256, _quicConnectTimeout, _fixedQUICPort)
        }
        guard state.2 else {
            return try fallbackProvider.makePeerConnection(configuration: configuration, delegate: delegate)
        }
        return QUICPeerConnection(
            remoteHost: state.0,
            fixedQUICPort: state.8,
            sessionTokenHex: state.1,
            enableDatagrams: state.3,
            allowZeroRTT: state.4,
            localIdentity: state.5,
            localCertificateSHA256: state.6,
            quicConnectTimeout: state.7,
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
/// - **Safe TCP fallback**:
///   1. If `setRemoteDescription` receives a v1 `LANSessionDescriptor` without `quicPort`,
///      the connection immediately delegates to `LANPeerConnection`.
///   2. In `createAnswer()`, the host starts both a QUIC UDP listener (`quicPort`) and a TCP
///      fallback listener (`dataPort`). If QUIC fails or times out on the client (e.g. UDP
///      blocked), the client transparently falls back to `dataPort`.
@available(macOS 13.0, iOS 16.0, *)
public final class QUICPeerConnection: PeerConnectionProtocol, LANTransportSecurityConfigurable, TransportReliabilityReporting, BinaryHotPathTransporting, @unchecked Sendable {
    public static let alpnProtocol = "vamp-wire-v2"
    private static let maxPendingAcceptedGroups = 4
    /// `NWMultiplexGroup` can surface an implicit initial stream alongside the client's
    /// explicit `authStream`, so allow up to 2 pre-auth streams per pending group on the
    /// shared `pendingAuthQueue` before rejecting the candidate.
    private static let maxPendingAuthStreamsPerGroup = 2
    private static let frameHeaderSize = 5
    private static let maxFramePayloadBytes = 16_777_216
    /// Reserved internal wire tag for the per-connection QUIC transport authentication
    /// handshake (`HMAC-SHA256(sessionToken, "vamp-quic-auth-v1:" + serverCertSHA256)`).
    private static let transportAuthTag: UInt8 = 0xFE
    private static let transportAuthProofSize = 32
    private static let transportAuthAckPayload = Data([0x01])
    private static let reservedHotPathTags: Set<UInt8> = Set(BinaryHotPathTag.allCases.map(\.rawValue))
        .union([transportAuthTag])

    private let lock = NSLock()
    private weak var delegate: (any PeerConnectionDelegate)?
    private let remoteHost: String?
    private let fixedQUICPort: UInt16?
    private var sessionTokenHex: String?
    private let enableDatagrams: Bool
    private let allowZeroRTT: Bool
    private var localIdentity: sec_identity_t?
    private var localCertificateSHA256: String?
    private let quicConnectTimeout: TimeInterval
    private let fallbackProvider: LANPeerConnectionProvider
    private let fallbackConfiguration: WebRTCConfiguration
    private let logger = Logger(subsystem: "com.remotedesktop.transport", category: "QUICPeerConn")

    // Active QUIC transport state
    private let pendingAuthQueue = DispatchQueue(label: "com.remotedesktop.quic.auth", qos: .userInitiated)
    private var listener: NWListener?
    private var connectionGroup: NWConnectionGroup?
    private var pendingGroups: [ObjectIdentifier: NWConnectionGroup] = [:]
    private var pendingGroupTimers: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var pendingAuthStreamCounts: [ObjectIdentifier: Int] = [:]
    private var clientConnectTimeoutTimer: DispatchWorkItem?
    private var clientAuthStream: NWConnection?
    private var certificatePinMismatchDetected = false
    private var streamsByTag: [UInt8: NWConnection] = [:]
    private var datagramConnection: NWConnection?
    private var listenerPort: UInt16?
    private var isClosed = false
    private var quicEstablished = false
    private var tcpFallbackStarted = false
    private var didNotifyClientChannelsOpen = false
    var pendingHandshakeTimeout: TimeInterval = 5.0

    // Transparent TCP fallback (used on client when peer answers v1 or QUIC fails/times out,
    // and on host as a standby listener advertised via `dataPort` in QUICSessionDescriptor).
    private var activeTCPFallback: (any PeerConnectionProtocol)?
    private var clientTCPFallbackDelegate: ClientTCPFallbackDelegate?
    private var standbyHostTCPFallback: (any PeerConnectionProtocol)?
    private var standbyHostTCPDelegate: HostTCPFallbackDelegate?
    private var fallbackChannelsByLabel: [String: any DataChannelProtocol] = [:]
    private var fallbackChannelBridges: [String: HostTCPFallbackChannelBridge] = [:]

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
        localCertificateSHA256: String? = nil,
        quicConnectTimeout: TimeInterval = 3.0,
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
        self.localCertificateSHA256 = localCertificateSHA256
        self.quicConnectTimeout = quicConnectTimeout
        self.fallbackProvider = fallbackProvider
        self.fallbackConfiguration = fallbackConfiguration
        self.delegate = delegate
    }

    deinit {
        clientConnectTimeoutTimer?.cancel()
        clientAuthStream?.cancel()
        listener?.cancel()
        pendingGroupTimers.values.forEach { $0.cancel() }
        pendingGroups.values.forEach { $0.cancel() }
        streamsByTag.values.forEach { $0.cancel() }
        datagramConnection?.cancel()
        connectionGroup?.cancel()
        activeTCPFallback?.close()
        standbyHostTCPFallback?.close()
    }

    public func configureTransportSecurity(sessionTokenHex: String?) {
        let (activeFallback, standbyFallback) = lock.withLock { () -> ((any PeerConnectionProtocol)?, (any PeerConnectionProtocol)?) in
            self.sessionTokenHex = sessionTokenHex
            return (activeTCPFallback, standbyHostTCPFallback)
        }
        (activeFallback as? LANTransportSecurityConfigurable)?.configureTransportSecurity(sessionTokenHex: sessionTokenHex)
        (standbyFallback as? LANTransportSecurityConfigurable)?.configureTransportSecurity(sessionTokenHex: sessionTokenHex)
    }

    // MARK: - QUIC Parameters (TLS 1.3 + Pinned Ephemeral Identity + Streams/Datagrams)

    private static func validateSessionToken(_ sessionTokenHex: String?) throws {
        guard let sessionTokenHex,
              let token = DataChannelEnvelope.tokenFromHex(sessionTokenHex),
              token.count == 32 else {
            throw WebRTCSessionError.invalidState("A valid 32-byte session token is required for QUIC transport.")
        }
    }

    private static func makeBaseQUICOptions(isDatagram: Bool = false) -> NWProtocolQUIC.Options {
        let quicOptions = NWProtocolQUIC.Options(alpn: [alpnProtocol])
        // Do NOT set `direction` on the tunnel/group-level NWProtocolQUIC.Options;
        // `direction` is configured on individual stream options in `makeStreamOptions`.
        quicOptions.isDatagram = isDatagram
        quicOptions.idleTimeout = 15_000
        quicOptions.initialMaxData = 16 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalLocal = 4 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalRemote = 4 * 1024 * 1024
        quicOptions.initialMaxStreamsBidirectional = 16
        quicOptions.initialMaxStreamsUnidirectional = 8
        return quicOptions
    }

    public static func makeQUICServerParameters(
        sessionTokenHex: String?,
        localIdentity: sec_identity_t,
        allowZeroRTT: Bool = false,
        isDatagram: Bool = false
    ) throws -> NWParameters {
        try validateSessionToken(sessionTokenHex)
        let quicOptions = makeBaseQUICOptions(isDatagram: isDatagram)
        let secOptions = quicOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(secOptions, allowZeroRTT)
        sec_protocol_options_set_tls_resumption_enabled(secOptions, allowZeroRTT)
        sec_protocol_options_set_local_identity(secOptions, localIdentity)

        let params = NWParameters(quic: quicOptions)
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true
        return params
    }

    public static func makeQUICClientParameters(
        sessionTokenHex: String?,
        expectedServerCertSHA256: String?,
        allowZeroRTT: Bool = false,
        isDatagram: Bool = false,
        onPinMismatch: (@Sendable () -> Void)? = nil
    ) throws -> NWParameters {
        try validateSessionToken(sessionTokenHex)
        guard let expectedPin = expectedServerCertSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              expectedPin.count == 64,
              expectedPin.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw WebRTCSessionError.invalidState("A valid 64-hex server certificate SHA-256 pin is required for QUIC transport.")
        }

        let quicOptions = makeBaseQUICOptions(isDatagram: isDatagram)
        let secOptions = quicOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(secOptions, allowZeroRTT)
        sec_protocol_options_set_tls_resumption_enabled(secOptions, allowZeroRTT)

        let verifyQueue = DispatchQueue(label: "com.remotedesktop.quic.verify", qos: .userInitiated)
        sec_protocol_options_set_verify_block(secOptions, { _, trust, complete in
            let actual = QUICEphemeralIdentity.leafCertificateSHA256Hex(from: trust)
            let matched = (actual == expectedPin)
            if !matched {
                onPinMismatch?()
            }
            complete(matched)
        }, verifyQueue)

        let params = NWParameters(quic: quicOptions)
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true
        return params
    }

    private static func makeStreamOptions(isDatagram: Bool) -> NWProtocolQUIC.Options {
        let options = NWProtocolQUIC.Options(alpn: [alpnProtocol])
        if isDatagram {
            options.isDatagram = true
        } else {
            options.direction = .bidirectional
            options.isDatagram = false
        }
        return options
    }

    /// Computes the per-session client authentication proof bound to both the 32-byte
    /// session token and the host's ephemeral QUIC TLS certificate SHA-256 fingerprint.
    static func computeTransportAuthProof(
        sessionTokenHex: String?,
        serverCertificateSHA256: String?
    ) -> Data? {
        guard let sessionTokenHex,
              let token = DataChannelEnvelope.tokenFromHex(sessionTokenHex),
              token.count == 32,
              let certPin = serverCertificateSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              certPin.count == 64 else {
            return nil
        }
        let message = Data("vamp-quic-auth-v1:\(certPin)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: token))
        return Data(mac)
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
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
        let (activeFallback, standbyFallback) = lock.withLock { () -> ((any PeerConnectionProtocol)?, (any PeerConnectionProtocol)?) in
            binaryHotPathHandler = handler
            return (activeTCPFallback, standbyHostTCPFallback)
        }
        (activeFallback as? BinaryHotPathTransporting)?.setBinaryHotPathHandler(handler)
        (standbyFallback as? BinaryHotPathTransporting)?.setBinaryHotPathHandler(handler)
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
        let quicListenerInfo: (port: UInt16, certSHA256: String?)?
        do {
            let started = try await startQUICListener()
            quicListenerInfo = (started.0, started.1)
        } catch {
            // For example on macOS 13–14 hosts where in-memory ephemeral PKCS#12 import
            // isn't supported without touching the Keychain: fall back cleanly to v1 TCP.
            logger.warning("QUIC listener unavailable (\(error.localizedDescription)); answering with v1 TCP transport")
            quicListenerInfo = nil
        }

        guard let quicInfo = quicListenerInfo else {
            let fallback = try await startStandbyTCPFallbackListener(constraints: constraints)
            return fallback.answer
        }

        let fallbackTCPPort = (try? await startStandbyTCPFallbackListener(constraints: constraints))?.dataPort
        let (channelLabels, tagMap) = lock.withLock {
            (Array(channels.keys), Dictionary(uniqueKeysWithValues: channels.map { ($0.key, $0.value.channelTag) }))
        }
        let desc = QUICSessionDescriptor(
            dataPort: fallbackTCPPort,
            quicPort: quicInfo.port,
            transportProtocol: QUICSessionDescriptor.quicProtocolName,
            sessionID: UUID().uuidString,
            channels: channelLabels,
            channelTags: tagMap,
            supportsDatagrams: enableDatagrams,
            supportsZeroRTT: allowZeroRTT,
            serverCertificateSHA256: quicInfo.certSHA256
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
        // Do NOT notify delegate channels as open until the QUIC group actually reaches `.ready`.
        if let quicDesc = QUICSessionDescriptor.decoded(from: sdp.sdp),
           quicDesc.isQUICCapable,
           let quicPort = quicDesc.quicPort,
           let host = remoteHost {
            _ = ensureChannelsFromRemote(quicDesc.channels, tagMap: quicDesc.channelTags)
            connectQUICGroup(
                host: host,
                port: quicPort,
                expectedCertSHA256: quicDesc.serverCertificateSHA256,
                fallbackDescriptor: quicDesc
            )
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
        let connectTimer = clientConnectTimeoutTimer
        let authStream = clientAuthStream
        let streams = Array(streamsByTag.values)
        let dgram = datagramConnection
        let chs = Array(channels.values)
        let fallback = activeTCPFallback
        let standby = standbyHostTCPFallback
        listener = nil
        connectionGroup = nil
        pendingGroups.removeAll()
        pendingGroupTimers.removeAll()
        pendingAuthStreamCounts.removeAll()
        clientConnectTimeoutTimer = nil
        clientAuthStream = nil
        streamsByTag.removeAll()
        datagramConnection = nil
        channels.removeAll()
        channelsByTag.removeAll()
        fallbackChannelsByLabel.removeAll()
        fallbackChannelBridges.removeAll()
        binaryHotPathHandler = nil
        activeTCPFallback = nil
        clientTCPFallbackDelegate = nil
        standbyHostTCPFallback = nil
        standbyHostTCPDelegate = nil
        lock.unlock()

        connectTimer?.cancel()
        authStream?.cancel()
        for timer in timers { timer.cancel() }
        for ch in chs { ch.transitionState(.closed) }
        for stream in streams { stream.cancel() }
        dgram?.cancel()
        for p in pending { p.cancel() }
        group?.cancel()
        l?.cancel()
        fallback?.close()
        standby?.close()
        transitionState(.closed)
    }

    // MARK: - Host Standby TCP Fallback Listener

    private func startStandbyTCPFallbackListener(
        constraints: MediaConstraints?
    ) async throws -> (answer: SessionDescription, dataPort: UInt16?) {
        let (token, hotPathHandler, existingChannels) = lock.withLock {
            // Sort deterministically by channelTag so LANPeerConnection assigns the exact
            // same channel tags (e.g. control=0, video=1) advertised in QUICSessionDescriptor.
            let sorted = channels.values.sorted { $0.channelTag < $1.channelTag }
            return (sessionTokenHex, binaryHotPathHandler, sorted)
        }
        fallbackProvider.configureTransportSecurity(sessionTokenHex: token)
        let tcpDelegate = HostTCPFallbackDelegate(owner: self)
        let tcpPeer = try fallbackProvider.makePeerConnection(
            configuration: fallbackConfiguration,
            delegate: tcpDelegate
        )
        (tcpPeer as? BinaryHotPathTransporting)?.setBinaryHotPathHandler(hotPathHandler)

        var mappedChannels: [String: any DataChannelProtocol] = [:]
        var bridges: [String: HostTCPFallbackChannelBridge] = [:]
        for ch in existingChannels {
            let config: DataChannelConfiguration = ch.label == "video" ? .videoChannel : .controlChannel
            if let tcpChannel = tcpPeer.createDataChannel(config) {
                let bridge = HostTCPFallbackChannelBridge(owner: self, target: ch)
                tcpChannel.setDelegate(bridge)
                mappedChannels[ch.label] = tcpChannel
                bridges[ch.label] = bridge
            }
        }

        lock.withLock {
            standbyHostTCPFallback = tcpPeer
            standbyHostTCPDelegate = tcpDelegate
            fallbackChannelsByLabel = mappedChannels
            fallbackChannelBridges = bridges
        }

        let answer = try await tcpPeer.createAnswer(constraints: constraints)
        return (answer, LANSessionDescriptor.decoded(from: answer.sdp)?.dataPort)
    }

    fileprivate var allowsHostTCPFallbackBridge: Bool {
        lock.withLock { !isClosed && !quicEstablished && (activeTCPFallback != nil || standbyHostTCPFallback != nil) }
    }

    fileprivate func promoteStandbyHostTCPFallback(state: PeerConnectionState) {
        if state == .connected {
            let (shouldPromote, quicListener, pending, timers) = lock.withLock {
                () -> (Bool, NWListener?, [NWConnectionGroup], [DispatchWorkItem]) in
                guard !isClosed, !quicEstablished, let standby = standbyHostTCPFallback else {
                    return (false, nil, [], [])
                }
                activeTCPFallback = standby
                standbyHostTCPFallback = nil
                let l = listener
                listener = nil
                let p = Array(pendingGroups.values)
                pendingGroups.removeAll()
                let t = Array(pendingGroupTimers.values)
                pendingGroupTimers.removeAll()
                pendingAuthStreamCounts.removeAll()
                return (true, l, p, t)
            }
            if shouldPromote {
                logger.info("Client connected via TCP fallback port; promoting standby TCP transport")
                timers.forEach { $0.cancel() }
                pending.forEach { $0.cancel() }
                quicListener?.cancel()
                transitionState(.connected)
            }
        } else {
            let isActiveFallback = lock.withLock { activeTCPFallback != nil }
            if isActiveFallback {
                transitionState(state)
            }
        }
    }

    // MARK: - Client Safe TCP Fallback Activation

    private func activateTCPFallback(remoteAnswer: SessionDescription) async throws {
        guard lock.withLock({ delegate }) != nil else {
            throw WebRTCSessionError.invalidState("Delegate unavailable for TCP fallback")
        }
        let (token, localDesc, hotPathHandler, closed, alreadyActive) = lock.withLock {
            (sessionTokenHex, _localDesc, binaryHotPathHandler, isClosed, activeTCPFallback != nil)
        }
        guard !closed, !alreadyActive else { return }
        fallbackProvider.setRemoteHost(remoteHost)
        fallbackProvider.configureTransportSecurity(sessionTokenHex: token)
        // Route fallback callbacks through `self` so `WebRTCSessionManager.isCurrentPeerConnection`
        // recognizes them as belonging to this peer connection.
        let proxyDelegate = ClientTCPFallbackDelegate(owner: self)
        let tcpPeer = try fallbackProvider.makePeerConnection(
            configuration: fallbackConfiguration,
            delegate: proxyDelegate
        )
        (tcpPeer as? BinaryHotPathTransporting)?.setBinaryHotPathHandler(hotPathHandler)
        let stored = lock.withLock { () -> Bool in
            guard !isClosed, activeTCPFallback == nil else {
                return false
            }
            tcpFallbackStarted = true
            activeTCPFallback = tcpPeer
            clientTCPFallbackDelegate = proxyDelegate
            clientConnectTimeoutTimer?.cancel()
            clientConnectTimeoutTimer = nil
            return true
        }
        guard stored else {
            tcpPeer.close()
            return
        }
        if let localDesc {
            try await tcpPeer.setLocalDescription(localDesc)
        }
        guard lock.withLock({
            !isClosed && activeTCPFallback.map { ObjectIdentifier($0) == ObjectIdentifier(tcpPeer) } == true
        }) else {
            tcpPeer.close()
            return
        }
        try await tcpPeer.setRemoteDescription(remoteAnswer)
    }

    fileprivate func forwardClientTCPFallbackConnectionState(_ state: PeerConnectionState) {
        guard lock.withLock({ activeTCPFallback != nil }) else { return }
        let del = lock.withLock { () -> (any PeerConnectionDelegate)? in
            _connectionState = state
            return delegate
        }
        del?.peerConnection(self, didChangeConnectionState: state)
    }

    fileprivate func forwardClientTCPFallbackICEConnectionState(_ state: ICEConnectionState) {
        guard lock.withLock({ activeTCPFallback != nil }) else { return }
        let del = lock.withLock { () -> (any PeerConnectionDelegate)? in
            _iceConnectionState = state
            return delegate
        }
        del?.peerConnection(self, didChangeICEConnectionState: state)
    }

    fileprivate func forwardClientTCPFallbackICEGatheringState(_ state: ICEGatheringState) {
        guard lock.withLock({ activeTCPFallback != nil }) else { return }
        lock.withLock({ delegate })?.peerConnection(self, didChangeICEGatheringState: state)
    }

    fileprivate func forwardClientTCPFallbackICECandidate(_ candidate: ICECandidate) {
        guard lock.withLock({ activeTCPFallback != nil }) else { return }
        lock.withLock({ delegate })?.peerConnection(self, didGenerateICECandidate: candidate)
    }

    fileprivate func forwardClientTCPFallbackOpenDataChannel(_ channel: any DataChannelProtocol) {
        guard lock.withLock({ activeTCPFallback != nil }) else { return }
        lock.withLock({ delegate })?.peerConnection(self, didOpenDataChannel: channel)
    }

    private func triggerClientTCPFallbackIfAvailable(
        fallbackDescriptor: QUICSessionDescriptor,
        reason: String
    ) {
        let (shouldFallback, pinMismatch, oldGroup, oldAuthStream, timer) = lock.withLock {
            () -> (Bool, Bool, NWConnectionGroup?, NWConnection?, DispatchWorkItem?) in
            guard !isClosed, !quicEstablished, !tcpFallbackStarted, activeTCPFallback == nil else {
                return (false, false, nil, nil, nil)
            }
            tcpFallbackStarted = true
            let mismatch = certificatePinMismatchDetected
            let g = connectionGroup
            connectionGroup = nil
            let a = clientAuthStream
            clientAuthStream = nil
            let t = clientConnectTimeoutTimer
            clientConnectTimeoutTimer = nil
            return (true, mismatch, g, a, t)
        }
        timer?.cancel()
        oldAuthStream?.cancel()
        oldGroup?.cancel()
        guard shouldFallback else { return }

        if pinMismatch {
            logger.error("QUIC server certificate pin mismatch (\(reason, privacy: .public)); failing closed without TCP fallback")
            transitionState(.failed)
            return
        }

        guard let dataPort = fallbackDescriptor.dataPort else {
            logger.error("QUIC failed (\(reason, privacy: .public)) and answer provided no TCP fallback dataPort")
            transitionState(.failed)
            return
        }

        logger.warning("QUIC failed (\(reason, privacy: .public)); falling back to TCP dataPort \(dataPort)")
        let lanDesc = LANSessionDescriptor(
            dataPort: dataPort,
            sessionID: fallbackDescriptor.sessionID,
            channels: fallbackDescriptor.channels,
            channelTags: fallbackDescriptor.channelTags
        )
        let tcpAnswer = SessionDescription(type: .answer, sdp: lanDesc.encoded())
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.activateTCPFallback(remoteAnswer: tcpAnswer)
            } catch {
                self.logger.error("TCP fallback activation failed: \(error.localizedDescription)")
                self.transitionState(.failed)
            }
        }
    }

    // MARK: - Host: QUIC Listener

    private func ensureServerIdentity() throws -> (sec_identity_t, String?) {
        if let existing = lock.withLock({ localIdentity }) {
            return (existing, lock.withLock({ localCertificateSHA256 }))
        }
        let generated = try QUICEphemeralIdentity.generate()
        lock.withLock {
            localIdentity = generated.secIdentity
            localCertificateSHA256 = generated.certificateSHA256Hex
        }
        return (generated.secIdentity, generated.certificateSHA256Hex)
    }

    private func startQUICListener() async throws -> (UInt16, String?) {
        let token = lock.withLock { sessionTokenHex }
        let (identity, certSHA256) = try ensureServerIdentity()
        let params = try Self.makeQUICServerParameters(
            sessionTokenHex: token,
            localIdentity: identity,
            allowZeroRTT: allowZeroRTT,
            isDatagram: enableDatagrams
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
        return (port, certSHA256)
    }

    private func acceptConnectionGroup(_ group: NWConnectionGroup) {
        let groupID = ObjectIdentifier(group)
        let queue = DispatchQueue(label: "com.remotedesktop.quic.accepted", qos: .userInitiated)
        let timeoutWorkItem = DispatchWorkItem { [weak self, weak group] in
            guard let self, let group else { return }
            let timedOut = self.lock.withLock { () -> Bool in
                self.pendingGroupTimers.removeValue(forKey: groupID)
                self.pendingAuthStreamCounts.removeValue(forKey: groupID)
                return self.pendingGroups.removeValue(forKey: groupID) != nil
            }
            if timedOut {
                self.logger.warning("Dropping unauthenticated QUIC candidate after handshake timeout")
                group.cancel()
            }
        }

        let (admitted, timeout) = lock.withLock { () -> (Bool, TimeInterval) in
            guard !isClosed,
                  !quicEstablished,
                  activeTCPFallback == nil,
                  pendingGroups.count < Self.maxPendingAcceptedGroups else {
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

        // Network.framework requires a receive handler on NWConnectionGroup before `start(queue:)`
        // or the group stays silently in `.setup` and never transitions to `.ready`.
        // Ignore datagrams until this specific group is authenticated and promoted.
        group.setReceiveHandler(maximumMessageSize: 65536, rejectOversizedMessages: false) { [weak self] _, content, _ in
            guard let self, let content else { return }
            guard self.lock.withLock({ self.connectionGroup === group && self.quicEstablished }) else { return }
            self.handleDatagramPayload(content)
        }
        group.newConnectionHandler = { [weak self] stream in
            guard let self else {
                stream.cancel()
                return
            }
            let (isPromoted, isPending) = self.lock.withLock {
                (self.connectionGroup === group && self.quicEstablished, self.pendingGroups[groupID] === group)
            }
            if isPromoted {
                self.handleIncomingStream(stream, on: group)
            } else if isPending {
                self.handlePendingAuthStream(stream, on: group)
            } else {
                stream.cancel()
            }
        }
        group.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                // TLS 1.3 handshake completed, but the client is NOT authenticated yet.
                // Stay in `pendingGroups` under `pendingHandshakeTimeout` until the client
                // proves knowledge of `sessionTokenHex` via `transportAuthTag` (`0xFE`).
                self.logger.debug("QUIC candidate TLS ready; awaiting client transport auth proof")
            case .failed(let error):
                let (wasPending, isActive, timer) = self.lock.withLock { () -> (Bool, Bool, DispatchWorkItem?) in
                    let timer = self.pendingGroupTimers.removeValue(forKey: groupID)
                    self.pendingAuthStreamCounts.removeValue(forKey: groupID)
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
                    self.pendingAuthStreamCounts.removeValue(forKey: groupID)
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

    private func rejectPendingCandidate(_ group: NWConnectionGroup, stream: NWConnection?, reason: String) {
        let groupID = ObjectIdentifier(group)
        let (wasPending, timer) = lock.withLock { () -> (Bool, DispatchWorkItem?) in
            let removed = pendingGroups.removeValue(forKey: groupID) != nil
            pendingAuthStreamCounts.removeValue(forKey: groupID)
            let t = pendingGroupTimers.removeValue(forKey: groupID)
            return (removed, t)
        }
        timer?.cancel()
        stream?.cancel()
        guard wasPending else { return }
        logger.warning("Rejecting unauthenticated QUIC candidate: \(reason, privacy: .public)")
        group.cancel()
    }

    private func handlePendingAuthStream(_ stream: NWConnection, on group: NWConnectionGroup) {
        let groupID = ObjectIdentifier(group)
        let admitted = lock.withLock { () -> Bool in
            guard pendingGroups[groupID] === group else { return false }
            let nextCount = (pendingAuthStreamCounts[groupID] ?? 0) + 1
            guard nextCount <= Self.maxPendingAuthStreamsPerGroup else { return false }
            pendingAuthStreamCounts[groupID] = nextCount
            return true
        }
        guard admitted else {
            rejectPendingCandidate(group, stream: stream, reason: "excess pre-auth streams on pending group")
            return
        }
        stream.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receivePendingAuthFrame(on: stream, group: group)
            case .failed, .cancelled:
                stream.cancel()
            default:
                break
            }
        }
        stream.start(queue: pendingAuthQueue)
    }

    private func receivePendingAuthFrame(on stream: NWConnection, group: NWConnectionGroup) {
        stream.receive(minimumIncompleteLength: Self.frameHeaderSize, maximumLength: Self.frameHeaderSize) { [weak self] headerData, _, _, error in
            guard let self else { return }
            guard error == nil, let headerData, headerData.count == Self.frameHeaderSize else {
                self.rejectPendingCandidate(group, stream: stream, reason: "missing transport auth header")
                return
            }
            let tag = headerData[headerData.startIndex]
            let lenBytes = headerData.subdata(in: (headerData.startIndex + 1)..<(headerData.startIndex + 5))
            var lenBE: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &lenBE) { lenBytes.copyBytes(to: $0) }
            let payloadLen = Int(UInt32(bigEndian: lenBE))
            guard tag == Self.transportAuthTag, payloadLen == Self.transportAuthProofSize else {
                self.rejectPendingCandidate(group, stream: stream, reason: "unexpected pre-auth frame tag=\(tag) len=\(payloadLen)")
                return
            }
            stream.receive(minimumIncompleteLength: payloadLen, maximumLength: payloadLen) { [weak self] payloadData, _, _, error in
                guard let self else { return }
                guard error == nil, let payloadData, payloadData.count == Self.transportAuthProofSize else {
                    self.rejectPendingCandidate(group, stream: stream, reason: "truncated transport auth proof")
                    return
                }
                let (token, certSHA256) = self.lock.withLock { (self.sessionTokenHex, self.localCertificateSHA256) }
                guard let expectedProof = Self.computeTransportAuthProof(
                    sessionTokenHex: token,
                    serverCertificateSHA256: certSHA256
                ), Self.constantTimeEqual(payloadData, expectedProof) else {
                    self.rejectPendingCandidate(group, stream: stream, reason: "invalid transport auth proof")
                    return
                }
                self.promoteAuthenticatedCandidate(group, authStream: stream)
            }
        }
    }

    private func promoteAuthenticatedCandidate(_ group: NWConnectionGroup, authStream: NWConnection) {
        let groupID = ObjectIdentifier(group)
        let (promoted, quicListener, otherPending, allTimers, unusedTCP) = lock.withLock {
            () -> (Bool, NWListener?, [NWConnectionGroup], [DispatchWorkItem], (any PeerConnectionProtocol)?) in
            guard !isClosed,
                  !quicEstablished,
                  activeTCPFallback == nil,
                  pendingGroups.removeValue(forKey: groupID) != nil else {
                return (false, nil, [], [], nil)
            }
            connectionGroup = group
            quicEstablished = true
            // Stop accepting any new connections once the authenticated client is established,
            // preventing a second peer from hijacking or evicting the active session.
            let l = listener
            listener = nil
            let others = Array(pendingGroups.values)
            pendingGroups.removeAll()
            let timers = Array(pendingGroupTimers.values)
            pendingGroupTimers.removeAll()
            pendingAuthStreamCounts.removeAll()
            let tcp = standbyHostTCPFallback
            standbyHostTCPFallback = nil
            standbyHostTCPDelegate = nil
            fallbackChannelsByLabel.removeAll()
            fallbackChannelBridges.removeAll()
            return (true, l, others, timers, tcp)
        }
        guard promoted else {
            authStream.cancel()
            group.cancel()
            return
        }
        allTimers.forEach { $0.cancel() }
        otherPending.forEach { $0.cancel() }
        quicListener?.cancel()
        unusedTCP?.close()

        // Acknowledge client authentication cleanly with FIN (never RESET_STREAM) so the
        // client receives the ack before opening logical channels.
        var ackFrame = Data(capacity: Self.frameHeaderSize + Self.transportAuthAckPayload.count)
        ackFrame.append(Self.transportAuthTag)
        var lenBE = UInt32(Self.transportAuthAckPayload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { ackFrame.append(contentsOf: $0) }
        ackFrame.append(Self.transportAuthAckPayload)
        authStream.send(
            content: ackFrame,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { _ in }
        )

        onGroupEstablished(group, isClient: false)
    }

    // MARK: - Client: QUIC Multiplex Group Connect

    private func connectQUICGroup(
        host: String,
        port: UInt16,
        expectedCertSHA256: String?,
        fallbackDescriptor: QUICSessionDescriptor
    ) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            triggerClientTCPFallbackIfAvailable(fallbackDescriptor: fallbackDescriptor, reason: "invalid QUIC port")
            return
        }
        guard let expectedPin = expectedCertSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              expectedPin.count == 64,
              expectedPin.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            logger.error("QUIC answer missing valid 64-hex server certificate SHA-256 pin; failing closed")
            transitionState(.failed)
            return
        }
        let token = lock.withLock { () -> String? in
            certificatePinMismatchDetected = false
            return sessionTokenHex
        }
        let params: NWParameters
        do {
            params = try Self.makeQUICClientParameters(
                sessionTokenHex: token,
                expectedServerCertSHA256: expectedPin,
                allowZeroRTT: allowZeroRTT,
                isDatagram: enableDatagrams,
                onPinMismatch: { [weak self] in
                    self?.lock.withLock { self?.certificatePinMismatchDetected = true }
                }
            )
        } catch {
            logger.error("QUIC client parameter setup failed: \(error.localizedDescription)")
            transitionState(.failed)
            return
        }

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let descriptor = NWMultiplexGroup(to: endpoint)
        let group = NWConnectionGroup(with: descriptor, using: params)
        let queue = DispatchQueue(label: "com.remotedesktop.quic.client", qos: .userInteractive)

        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            self?.triggerClientTCPFallbackIfAvailable(
                fallbackDescriptor: fallbackDescriptor,
                reason: "QUIC handshake timed out after \(self?.quicConnectTimeout ?? 3.0)s"
            )
        }
        lock.withLock {
            connectionGroup = group
            clientConnectTimeoutTimer?.cancel()
            clientConnectTimeoutTimer = timeoutWorkItem
        }
        transitionState(.connecting)
        queue.asyncAfter(deadline: .now() + quicConnectTimeout, execute: timeoutWorkItem)

        // Required by Network.framework before `start(queue:)` so NWConnectionGroup initiates handshake.
        group.setReceiveHandler(maximumMessageSize: 65536, rejectOversizedMessages: false) { [weak self] _, content, _ in
            guard let self, let content else { return }
            guard self.lock.withLock({ self.connectionGroup === group && self.quicEstablished }) else { return }
            self.handleDatagramPayload(content)
        }
        group.newConnectionHandler = { [weak self] stream in
            guard let self else {
                stream.cancel()
                return
            }
            // The host's identity is already verified via TLS 1.3 leaf certificate SHA-256 pinning
            // before `group` reaches `.ready`, so accept streams on this pinned group immediately
            // (avoids racing with the host's first post-auth outbound stream before the ack completes).
            guard self.lock.withLock({ !self.isClosed && self.connectionGroup === group }) else {
                stream.cancel()
                return
            }
            self.handleIncomingStream(stream, on: group)
        }
        group.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let shouldAuthenticate = self.lock.withLock {
                    !self.isClosed
                        && self.connectionGroup === group
                        && self.activeTCPFallback == nil
                        && !self.tcpFallbackStarted
                        && !self.quicEstablished
                }
                guard shouldAuthenticate else {
                    group.cancel()
                    return
                }
                self.performClientTransportAuth(
                    on: group,
                    expectedCertSHA256: expectedPin,
                    fallbackDescriptor: fallbackDescriptor
                )
            case .failed(let error):
                self.logger.error("QUIC client group failed: \(error.localizedDescription)")
                let (wasEstablished, pinMismatch, timer, authStream) = self.lock.withLock {
                    () -> (Bool, Bool, DispatchWorkItem?, NWConnection?) in
                    if self.certificatePinMismatchDetected {
                        let t = self.clientConnectTimeoutTimer
                        self.clientConnectTimeoutTimer = nil
                        let a = self.clientAuthStream
                        self.clientAuthStream = nil
                        if self.connectionGroup === group { self.connectionGroup = nil }
                        return (self.quicEstablished, true, t, a)
                    }
                    return (self.quicEstablished, false, nil, nil)
                }
                if pinMismatch {
                    timer?.cancel()
                    authStream?.cancel()
                    self.logger.error("QUIC server certificate pin mismatch; failing closed without TCP fallback")
                    self.transitionState(.failed)
                } else if !wasEstablished {
                    self.triggerClientTCPFallbackIfAvailable(
                        fallbackDescriptor: fallbackDescriptor,
                        reason: error.localizedDescription
                    )
                } else if self.lock.withLock({ self.connectionGroup === group }) {
                    self.transitionState(.failed)
                }
                group.cancel()
            case .cancelled:
                if self.lock.withLock({ self.connectionGroup === group && self.activeTCPFallback == nil && !self.tcpFallbackStarted }) {
                    self.transitionState(.closed)
                }
            default:
                break
            }
        }
        group.start(queue: queue)
    }

    private func performClientTransportAuth(
        on group: NWConnectionGroup,
        expectedCertSHA256: String,
        fallbackDescriptor: QUICSessionDescriptor
    ) {
        let token = lock.withLock { sessionTokenHex }
        guard let proof = Self.computeTransportAuthProof(
            sessionTokenHex: token,
            serverCertificateSHA256: expectedCertSHA256
        ), let authStream = NWConnection(from: group, using: Self.makeStreamOptions(isDatagram: false)) else {
            transitionState(.failed)
            return
        }
        lock.withLock {
            clientAuthStream?.cancel()
            clientAuthStream = authStream
        }

        var authFrame = Data(capacity: Self.frameHeaderSize + proof.count)
        authFrame.append(Self.transportAuthTag)
        var lenBE = UInt32(proof.count).bigEndian
        withUnsafeBytes(of: &lenBE) { authFrame.append(contentsOf: $0) }
        authFrame.append(proof)

        let authQueue = DispatchQueue(label: "com.remotedesktop.quic.client.auth", qos: .userInteractive)
        authStream.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                authStream.send(
                    content: authFrame,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] error in
                        guard let self else { return }
                        if let error {
                            self.logger.error("QUIC client auth send failed: \(error.localizedDescription)")
                            self.triggerClientTCPFallbackIfAvailable(
                                fallbackDescriptor: fallbackDescriptor,
                                reason: "QUIC transport auth send failed"
                            )
                        }
                    }
                )
                let expectedAckSize = Self.frameHeaderSize + Self.transportAuthAckPayload.count
                authStream.receive(minimumIncompleteLength: expectedAckSize, maximumLength: expectedAckSize) { [weak self] ackData, _, _, error in
                    guard let self else { return }
                    guard error == nil,
                          let ackData,
                          ackData.count == expectedAckSize,
                          ackData[ackData.startIndex] == Self.transportAuthTag,
                          ackData.suffix(Self.transportAuthAckPayload.count) == Self.transportAuthAckPayload else {
                        authStream.cancel()
                        self.logger.error("QUIC host rejected or dropped transport auth handshake")
                        let (shouldFail, timer) = self.lock.withLock { () -> (Bool, DispatchWorkItem?) in
                            guard !self.isClosed, self.connectionGroup === group, !self.quicEstablished else {
                                return (false, nil)
                            }
                            let t = self.clientConnectTimeoutTimer
                            self.clientConnectTimeoutTimer = nil
                            self.clientAuthStream = nil
                            self.connectionGroup = nil
                            return (true, t)
                        }
                        timer?.cancel()
                        group.cancel()
                        if shouldFail {
                            self.transitionState(.failed)
                        }
                        return
                    }

                    let (shouldEstablish, timer) = self.lock.withLock { () -> (Bool, DispatchWorkItem?) in
                        guard !self.isClosed, self.connectionGroup === group, self.activeTCPFallback == nil, !self.tcpFallbackStarted else {
                            return (false, nil)
                        }
                        self.quicEstablished = true
                        let t = self.clientConnectTimeoutTimer
                        self.clientConnectTimeoutTimer = nil
                        if self.clientAuthStream === authStream {
                            self.clientAuthStream = nil
                        }
                        return (true, t)
                    }
                    timer?.cancel()
                    authStream.cancel()
                    guard shouldEstablish else {
                        group.cancel()
                        return
                    }
                    self.onGroupEstablished(group, isClient: true)
                }
            case .failed(let error):
                self.logger.error("QUIC client auth stream failed: \(error.localizedDescription)")
                if self.lock.withLock({ !self.quicEstablished && self.connectionGroup === group }) {
                    self.triggerClientTCPFallbackIfAvailable(
                        fallbackDescriptor: fallbackDescriptor,
                        reason: error.localizedDescription
                    )
                }
            default:
                break
            }
        }
        authStream.start(queue: authQueue)
    }

    private func onGroupEstablished(_ group: NWConnectionGroup, isClient: Bool) {
        if enableDatagrams {
            let dgramOptions = Self.makeStreamOptions(isDatagram: true)
            if let dgramConn = NWConnection(from: group, using: dgramOptions) {
                lock.withLock { datagramConnection = dgramConn }
                let dgramQueue = DispatchQueue(label: "com.remotedesktop.quic.datagram", qos: .userInteractive)
                dgramConn.start(queue: dgramQueue)
                receiveDatagrams(on: dgramConn)
            }
        }

        let (existingChannels, del, notifyOpen) = lock.withLock {
            () -> ([QUICDataChannel], (any PeerConnectionDelegate)?, Bool) in
            let shouldNotify = isClient && !didNotifyClientChannelsOpen
            if shouldNotify { didNotifyClientChannelsOpen = true }
            let sorted = channels.values.sorted { $0.channelTag < $1.channelTag }
            return (sorted, delegate, shouldNotify)
        }
        for ch in existingChannels {
            ch.transitionState(.open)
            if notifyOpen {
                del?.peerConnection(self, didOpenDataChannel: ch)
            }
        }
        transitionState(.connected)
    }

    // MARK: - Independent Streams & Datagrams Framing

    fileprivate func sendChannelData(
        label: String,
        channelTag: UInt8,
        payload: Data,
        preferDatagram: Bool,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> Bool {
        if let fallbackChannel = lock.withLock({ activeTCPFallback != nil ? fallbackChannelsByLabel[label] : nil }) {
            let ok = fallbackChannel.send(payload)
            completion(ok ? nil : WebRTCSessionError.dataChannelUnavailable)
            return ok
        }
        return sendFramedData(
            channelTag: channelTag,
            payload: payload,
            preferDatagram: preferDatagram,
            completion: completion
        )
    }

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
           frame.count <= VideoFrameData.defaultDatagramFragmentBytes + Self.frameHeaderSize {
            dgramConn.send(content: frame, completion: .contentProcessed { error in
                completion(error)
            })
            return true
        }

        let streamKey = streamRoutingKey(forTag: channelTag)
        guard let stream = ensureStream(forTag: streamKey) else {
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

    /// Maps control-authenticated hot-path tags (`0x05` input, `0x06` file chunks) onto the
    /// same ordered QUIC stream as the `control` channel so WebRTCSessionManager's strictly
    /// monotonic control-auth replay counter never reorders across streams.
    /// Video (`0x01`) and audio (`0x04`) keep independent streams so media traffic never
    /// head-of-line blocks control or input.
    private func streamRoutingKey(forTag tag: UInt8) -> UInt8 {
        if tag == BinaryHotPathTag.input.rawValue || tag == BinaryHotPathTag.fileChunk.rawValue {
            return lock.withLock { channels["control"]?.channelTag ?? 0 }
        }
        return tag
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
            case .failed:
                self.lock.withLock {
                    if self.streamsByTag[tag] === stream {
                        self.streamsByTag.removeValue(forKey: tag)
                    }
                }
                stream.cancel()
            case .cancelled:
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
            switch state {
            case .ready:
                self.receiveStreamFrame(on: stream)
            case .failed, .cancelled:
                stream.cancel()
            default:
                break
            }
        }
        stream.start(queue: queue)
    }

    private func handleDatagramPayload(_ content: Data) {
        guard content.count >= Self.frameHeaderSize else { return }
        let tag = content[content.startIndex]
        let lenBytes = content[(content.startIndex + 1)..<(content.startIndex + 5)]
        var lenBE: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &lenBE) { lenBytes.copyBytes(to: $0) }
        let payloadLen = Int(UInt32(bigEndian: lenBE))
        if payloadLen >= 0, content.count >= Self.frameHeaderSize + payloadLen {
            let payload = Data(content[(content.startIndex + Self.frameHeaderSize)..<(content.startIndex + Self.frameHeaderSize + payloadLen)])
            dispatchFrame(tag: tag, payload: payload)
        }
    }

    private func receiveDatagrams(on conn: NWConnection) {
        conn.receiveMessage { [weak self] content, _, _, error in
            guard let self else { return }
            if let content {
                self.handleDatagramPayload(content)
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
                guard let payloadData, payloadData.count == payloadLen else {
                    stream.cancel()
                    return
                }
                self.dispatchFrame(tag: tag, payload: payloadData)
                if error != nil || isComplete {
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
                logger.warning("Dropping QUIC frame with unrecognized or conflicting channel tag \(tag)")
                return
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

// MARK: - Host Standby TCP Fallback Adapters

@available(macOS 13.0, iOS 16.0, *)
private final class ClientTCPFallbackDelegate: PeerConnectionDelegate, @unchecked Sendable {
    private weak var owner: QUICPeerConnection?

    init(owner: QUICPeerConnection) {
        self.owner = owner
    }

    func peerConnection(_ pc: any PeerConnectionProtocol, didChangeConnectionState state: PeerConnectionState) {
        owner?.forwardClientTCPFallbackConnectionState(state)
    }

    func peerConnection(_ pc: any PeerConnectionProtocol, didChangeICEConnectionState state: ICEConnectionState) {
        owner?.forwardClientTCPFallbackICEConnectionState(state)
    }

    func peerConnection(_ pc: any PeerConnectionProtocol, didChangeICEGatheringState state: ICEGatheringState) {
        owner?.forwardClientTCPFallbackICEGatheringState(state)
    }

    func peerConnection(_ pc: any PeerConnectionProtocol, didGenerateICECandidate candidate: ICECandidate) {
        owner?.forwardClientTCPFallbackICECandidate(candidate)
    }

    func peerConnection(_ pc: any PeerConnectionProtocol, didOpenDataChannel channel: any DataChannelProtocol) {
        owner?.forwardClientTCPFallbackOpenDataChannel(channel)
    }
}

@available(macOS 13.0, iOS 16.0, *)
private final class HostTCPFallbackDelegate: PeerConnectionDelegate, @unchecked Sendable {
    private weak var owner: QUICPeerConnection?

    init(owner: QUICPeerConnection) {
        self.owner = owner
    }

    func peerConnection(_ pc: any PeerConnectionProtocol, didChangeConnectionState state: PeerConnectionState) {
        owner?.promoteStandbyHostTCPFallback(state: state)
    }

    func peerConnection(_ pc: any PeerConnectionProtocol, didChangeICEConnectionState state: ICEConnectionState) {}
    func peerConnection(_ pc: any PeerConnectionProtocol, didChangeICEGatheringState state: ICEGatheringState) {}
    func peerConnection(_ pc: any PeerConnectionProtocol, didGenerateICECandidate candidate: ICECandidate) {}
    func peerConnection(_ pc: any PeerConnectionProtocol, didOpenDataChannel channel: any DataChannelProtocol) {}
}

@available(macOS 13.0, iOS 16.0, *)
private final class HostTCPFallbackChannelBridge: DataChannelDelegate, @unchecked Sendable {
    private weak var owner: QUICPeerConnection?
    private weak var target: QUICDataChannel?

    init(owner: QUICPeerConnection, target: QUICDataChannel) {
        self.owner = owner
        self.target = target
    }

    func dataChannel(_ channel: any DataChannelProtocol, didChangeState state: DataChannelState) {
        guard owner?.allowsHostTCPFallbackBridge == true else { return }
        target?.transitionState(state)
    }

    func dataChannel(_ channel: any DataChannelProtocol, didReceiveData data: Data) {
        guard owner?.allowsHostTCPFallbackBridge == true else { return }
        target?.receiveData(data)
    }
}

// MARK: - QUIC Data Channel

@available(macOS 13.0, iOS 16.0, *)
public final class QUICDataChannel: DataChannelProtocol, @unchecked Sendable {
    private static let maxPendingInboundFrames = 128
    private static let maxPendingInboundBytes = 8 * 1024 * 1024

    public let label: String
    let channelTag: UInt8
    private let preferDatagram: Bool
    private weak var connection: QUICPeerConnection?
    private let lock = NSLock()
    private var _readyState: DataChannelState = .connecting
    private var _bufferedAmount: UInt64 = 0
    private weak var _delegate: (any DataChannelDelegate)?
    private var pendingInboundPayloads: [Data] = []
    private var pendingInboundBytes = 0
    private var isDrainingPending = false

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

    public func send(_ data: Data) -> Bool {
        let framedByteCount = UInt64(data.count + 5)
        lock.withLock { _bufferedAmount &+= framedByteCount }
        guard let connection,
              connection.sendChannelData(
                label: label,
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
