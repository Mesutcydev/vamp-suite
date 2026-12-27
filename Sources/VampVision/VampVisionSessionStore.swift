import CoreGraphics
import CryptoKit
import Diagnostics
import Discovery
import Foundation
import Permissions
import SharedModels
import SharedProtocol
import SharedUtilities
import SwiftUI
import TransportWebRTC
import VideoToolbox
import os

private enum VampVisionConnectError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        }
    }
}

/// Coordinates Bonjour discovery, authenticated signaling/WebRTC transport,
/// signed host key exchange with fingerprint pinning, remote application listing,
/// spatial window stream targeting, and opt-in pointer/keyboard input.
@MainActor
final class VampVisionSessionStore: ObservableObject {
    @Published private(set) var discoveredHosts: [ResolvedHostEndpoint] = []
    @Published private(set) var connectionState: VampVisionConnectionState = .idle
    @Published private(set) var connectedHost: ResolvedHostEndpoint?
    @Published private(set) var applications: [RemoteApplication] = []
    @Published private(set) var activeWindowTarget: VampVisionWindowTarget?
    @Published private(set) var latestFrameImage: CGImage?
    @Published private(set) var latestFrameSize: CGSize = CGSize(width: 1280, height: 800)
    @Published private(set) var framesDecodedCount: UInt64 = 0
    @Published private(set) var statusBanner: String?
    @Published private(set) var pendingHostConfirmation: VampVisionPendingHostConfirmation?
    @Published private(set) var trustedHostFingerprint: String?
    @Published private(set) var trustRevision: Int = 0
    @Published private(set) var streamGeometry: VampVisionStreamGeometry?
    @Published private(set) var isInputEnabled = false
    @Published private(set) var isDragLocked = false
    @Published private(set) var hostBlocksInput = false
    @Published private(set) var inputError: String?

    let identityService: CryptoIdentityService
    let clientIdentity: ClientIdentity
    let inputController: VampVisionInputController

    private let browser = BonjourHostDiscoveryBrowser()
    private let eventLogStore = InMemoryEventLogStore()
    private let decoder = VampVisionVideoDecoder()
    private let trustStore = VampVisionTrustStore()
    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop.vision", category: "SessionStore")

    private var discoveryTask: Task<Void, Never>?
    private var signalingTask: Task<Void, Never>?
    private var dataChannelTask: Task<Void, Never>?
    private var dataChannelStateTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var videoFrameTask: Task<Void, Never>?
    private var sentControlAuthForSessionID: UUID?

    private var signalingService: BonjourSignalingService?
    private var peerConnectionProvider: LANPeerConnectionProvider?
    private var sessionManager: WebRTCSessionManager?
    private var activeSessionID: UUID?

    // Signed key exchange / trust state for the connection in flight.
    private var expectedHostFingerprint: String?
    private var expectedSessionTokenHex: String?
    private var pendingHostKeyNonce: Data?
    private var receivedHostKeyBundle: SignedHostKeyBundle?
    private var hostKeyExchangeVerified = false
    private var hostConfirmationAccepted = false
    private var offerSentForSessionID: UUID?

    init() {
        let identity = CryptoIdentityService(tag: "com.mesutcy.remotedesktop.vision.identity")
        self.identityService = identity
        let fingerprint = identity.fingerprint
        let stableID = ClientIdentity.stableID(publicKeyFingerprint: fingerprint) ?? UUID()
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        self.clientIdentity = ClientIdentity(
            id: stableID,
            displayName: "Apple Vision Pro",
            deviceModel: "Apple Vision Pro",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            appVersion: appVersion,
            publicKeyFingerprint: fingerprint
        )
        let controller = VampVisionInputController()
        self.inputController = controller
        controller.onFailure = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.inputError = message
            }
        }

        decoder.onDecodedImage = { [weak self] image, width, height in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestFrameImage = image
                self.latestFrameSize = CGSize(width: max(1, width), height: max(1, height))
                self.framesDecodedCount &+= 1
            }
        }
        decoder.onNeedsKeyframe = { [weak self] in
            Task { @MainActor [weak self] in
                self?.requestKeyframe()
            }
        }
    }

    // MARK: - Discovery

    func startDiscovery() {
        guard discoveryTask == nil else { return }
        discoveryTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.browser.startBrowsing(
                    serviceType: LANDiscoveryConstants.serviceType,
                    domain: LANDiscoveryConstants.defaultDomain
                )
            } catch {
                self.logger.error("Bonjour browse start failed: \(error.localizedDescription)")
                return
            }

            for await event in self.browser.events() {
                guard !Task.isCancelled else { break }
                switch event {
                case .found(let endpoint), .updated(let endpoint):
                    if let index = self.discoveredHosts.firstIndex(where: { $0.id == endpoint.id }) {
                        self.discoveredHosts[index] = endpoint
                    } else {
                        self.discoveredHosts.append(endpoint)
                        self.discoveredHosts.sort { $0.metadata.displayName.localizedCaseInsensitiveCompare($1.metadata.displayName) == .orderedAscending }
                    }
                case .removed(let hostID):
                    self.discoveredHosts.removeAll { $0.id == hostID }
                case .failed(let message):
                    self.statusBanner = message
                }
            }
        }
    }

    func stopDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
        Task { await browser.stopBrowsing() }
    }

    // MARK: - Connection

    func connect(to endpoint: ResolvedHostEndpoint) {
        Task {
            await performConnect(to: endpoint)
        }
    }

    func connectManual(hostAddress: String, port: UInt16 = RemoteDesktopConstants.defaultSignalingPort, displayName: String? = nil) {
        let trimmed = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            connectionState = .failed("Enter a LAN or Tailscale address.")
            return
        }
        let metadata = HostAdvertisementMetadata(
            protocolVersion: RemoteDesktopConstants.protocolVersion,
            hostID: UUID(),
            displayName: displayName?.isEmpty == false ? displayName! : trimmed,
            appVersion: "unknown",
            signalingPort: port,
            capabilities: [.supportsH264, .supportsAppStreaming]
        )
        let endpoint = ResolvedHostEndpoint(hostname: trimmed, port: port, metadata: metadata)
        connect(to: endpoint)
    }

    func disconnect() {
        signalingTask?.cancel()
        signalingTask = nil
        dataChannelTask?.cancel()
        dataChannelTask = nil
        dataChannelStateTask?.cancel()
        dataChannelStateTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        videoFrameTask?.cancel()
        videoFrameTask = nil
        sentControlAuthForSessionID = nil

        let manager = sessionManager
        let signaling = signalingService
        sessionManager = nil
        signalingService = nil
        peerConnectionProvider = nil
        activeSessionID = nil
        connectedHost = nil
        activeWindowTarget = nil
        applications = []
        latestFrameImage = nil
        framesDecodedCount = 0
        streamGeometry = nil
        isInputEnabled = false
        isDragLocked = false
        hostBlocksInput = false
        inputError = nil
        inputController.setEnabled(false)
        inputController.detach()
        pendingHostConfirmation = nil
        trustedHostFingerprint = nil
        expectedHostFingerprint = nil
        expectedSessionTokenHex = nil
        pendingHostKeyNonce = nil
        receivedHostKeyBundle = nil
        hostKeyExchangeVerified = false
        hostConfirmationAccepted = false
        offerSentForSessionID = nil
        decoder.reset()
        connectionState = .idle

        Task {
            await manager?.closeSession()
            signaling?.disconnect()
        }
    }

    private func performConnect(to endpoint: ResolvedHostEndpoint) async {
        disconnect()

        let hostName = endpoint.metadata.displayName
        connectionState = .connecting(hostName: hostName)
        statusBanner = nil
        inputError = nil

        let sessionID = UUID()
        activeSessionID = sessionID

        let signaling = BonjourSignalingService()
        signaling.identityService = identityService
        signaling.enforceSignedMessages = true
        signaling.localPeer = clientPeer()
        signaling.requireTLS = false
        signaling.connectionPIN = nil

        let provider = LANPeerConnectionProvider()
        provider.setRemoteHost(endpoint.hostname)
        let manager = WebRTCSessionManager(peerConnectionProvider: provider, configuration: .lanDefault)

        self.signalingService = signaling
        self.peerConnectionProvider = provider
        self.sessionManager = manager

        let trusted = trustStore.trustedHost(matching: endpoint)
        let pinnedFingerprint = trusted?.fingerprint
        let advertisedRaw = endpoint.metadata.publicKeyFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let advertisedFingerprint = VampVisionTrustStore.normalizedFingerprint(advertisedRaw)

        do {
            // A pinned fingerprint is the trust anchor; only fall back to the
            // (attacker-influenceable) advertisement for first-time TLS-PSK.
            let tlsFingerprint = pinnedFingerprint ?? advertisedFingerprint
            if !advertisedRaw.isEmpty, advertisedFingerprint == nil, pinnedFingerprint == nil {
                throw VampVisionConnectError.message("The Mac advertised an invalid secure identity. Update Vamp Sync on that Mac, then try again.")
            }

            let connectTimeout = signalingConnectTimeout(for: endpoint)
            if let fingerprint = tlsFingerprint {
                let tlsPort = endpoint.metadata.secureTLSPort ?? RemoteDesktopConstants.defaultTLSSignalingPort
                signaling.requireTLS = true
                signaling.connectionPIN = fingerprint
                do {
                    try await withTimeout(seconds: connectTimeout) {
                        try await signaling.connect(host: endpoint.hostname, port: tlsPort)
                    }
                } catch {
                    // A host that has a TLS identity is TLS-capable; refuse to
                    // silently downgrade to plaintext on a handshake failure.
                    signaling.requireTLS = false
                    signaling.connectionPIN = nil
                    signaling.disconnect()
                    throw VampVisionConnectError.message("Secure connection to the Mac failed. Make sure Vamp Sync is open and up to date on that Mac, then try again.")
                }
            } else {
                signaling.requireTLS = false
                signaling.connectionPIN = nil
                try await withTimeout(seconds: connectTimeout) {
                    try await signaling.connect(host: endpoint.hostname, port: endpoint.port)
                }
            }

            // The listener must be live before the key request so a fast bundle
            // reply cannot be missed.
            startSignalingListener(
                signaling: signaling,
                manager: manager,
                endpoint: endpoint,
                sessionID: sessionID
            )
            startDataChannelListener(manager: manager)
            startDataChannelStateObserver(manager: manager, sessionID: sessionID)
            startVideoFrameListener(manager: manager)

            // Authenticate the host's sealing key — and on first contact the Mac
            // itself — before anything secret is sent. Nil means an older host.
            let hostSealingKey = try await exchangeHostKey(
                signaling: signaling,
                endpoint: endpoint,
                sessionID: sessionID,
                trusted: trusted
            )

            let tokenData = ConnectionSecurity.generateSessionToken()
            let sessionTokenHex = ConnectionSecurity.tokenToHex(tokenData)
            expectedSessionTokenHex = sessionTokenHex
            provider.configureTransportSecurity(sessionTokenHex: sessionTokenHex)
            manager.configureControlChannelAuth(sessionTokenHex: sessionTokenHex)
            inputController.attach(sessionID: sessionID, webRTC: manager)

            try await manager.prepareSession(id: sessionID, role: .client)

            var offer = try await manager.createOffer(
                sessionID: sessionID,
                qualityPreset: .balanced,
                displayID: nil
            )
            offer.clientCapabilities = Self.clientCapabilities()
            if let hostSealingKey {
                // The host proved this key is its own. Seal to it or do not
                // connect: there is no plaintext fallback for a host that
                // completed the signed key exchange.
                guard let sealed = try? SessionTokenSealing.seal(tokenData, to: hostSealingKey) else {
                    throw VampVisionConnectError.message("Could not secure the connection to the Mac. Try again.")
                }
                offer.sealedSessionToken = sealed
                offer.sessionToken = nil
            } else if let kapkData = endpoint.metadata.keyAgreementPublicKey,
                      let recipientKey = try? P256.KeyAgreement.PublicKey(x963Representation: kapkData),
                      let sealed = try? SessionTokenSealing.seal(tokenData, to: recipientKey) {
                // Older Vamp Sync without the signed exchange: the advertised key
                // is unsigned, so this only blinds a passive observer. The user
                // already accepted the legacy pairing above.
                offer.sealedSessionToken = sealed
                offer.sessionToken = nil
            } else {
                // Older Vamp Sync that predates sealing.
                offer.sealedSessionToken = nil
                offer.sessionToken = sessionTokenHex
                _ = SessionTokenSealing.recordLegacyPlaintextTokenFallback(peerDescription: endpoint.metadata.displayName)
            }

            let envelope = SignalingEnvelope(
                protocolVersion: RemoteDesktopConstants.protocolVersion,
                sessionID: sessionID,
                sender: clientPeer(),
                recipient: hostPeer(for: endpoint),
                event: .offer(offer)
            )
            let message = VersionedSignalingMessage(
                minimumProtocolVersion: 1,
                envelope: envelope
            )

            // Set before the send: a fast host's answer can arrive while it is in flight.
            offerSentForSessionID = sessionID
            try await signaling.sendSignalingMessage(message)
            await eventLogStore.append(
                EventLogItem(
                    severity: .info,
                    category: "VampVision",
                    message: "Sent session offer to \(hostName)"
                )
            )
        } catch is CancellationError {
            logger.debug("Connection attempt cancelled for \(hostName)")
        } catch {
            logger.error("Connection failed for \(hostName): \(error.localizedDescription)")
            disconnect()
            connectionState = .failed(error.localizedDescription)
        }
    }

    // MARK: - Signed Key Exchange

    /// Ask the Mac for its signed key bundle and decide, under
    /// `VampVisionHostKeyExchangePolicy`, how this connection may proceed.
    /// Returns the authenticated sealing key, or nil for a Mac whose Vamp Sync
    /// predates the exchange. Throws when the connection must not proceed.
    private func exchangeHostKey(
        signaling: BonjourSignalingService,
        endpoint: ResolvedHostEndpoint,
        sessionID: UUID,
        trusted: VampVisionTrustedHost?
    ) async throws -> P256.KeyAgreement.PublicKey? {
        let nonce = ConnectionSecurity.generateSessionToken()
        receivedHostKeyBundle = nil
        pendingHostKeyNonce = nonce
        defer { pendingHostKeyNonce = nil }

        let request = VersionedSignalingMessage(
            minimumProtocolVersion: 1,
            envelope: SignalingEnvelope(
                protocolVersion: RemoteDesktopConstants.protocolVersion,
                sessionID: sessionID,
                sender: clientPeer(),
                recipient: hostPeer(for: endpoint),
                event: .hostKeyRequest(HostKeyRequestMessage(nonce: nonce))
            )
        )
        try await signaling.sendSignalingMessage(request)

        let deadline = Date().addingTimeInterval(VampVisionHostKeyExchangePolicy.timeout(for: trusted))
        while receivedHostKeyBundle == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            try ensureStillConnecting(sessionID)
        }

        let hostName = endpoint.metadata.displayName
        var acknowledgedOlderHost = false
        while true {
            var sealingKey: P256.KeyAgreement.PublicKey?
            let reply: VampVisionHostKeyExchangePolicy.Reply
            if let bundle = receivedHostKeyBundle {
                if let verified = SessionTokenSealing.verifyKeyBundle(bundle, nonce: nonce) {
                    sealingKey = verified.keyAgreementKey
                    reply = .verified(fingerprint: verified.fingerprint)
                } else {
                    reply = .invalid
                }
            } else {
                reply = .none
            }

            switch VampVisionHostKeyExchangePolicy.evaluate(reply: reply, trusted: trusted) {
            case .verified(let fingerprint, let needsConfirmation):
                if needsConfirmation {
                    try await confirmHostWithUser(
                        hostName: hostName,
                        fingerprint: fingerprint,
                        sessionID: sessionID
                    )
                }
                expectedHostFingerprint = fingerprint
                trustedHostFingerprint = fingerprint
                hostKeyExchangeVerified = true
                return sealingKey

            case .legacy(let needsConfirmation):
                if needsConfirmation, !acknowledgedOlderHost {
                    try await confirmHostWithUser(
                        hostName: hostName,
                        fingerprint: nil,
                        sessionID: sessionID
                    )
                    acknowledgedOlderHost = true
                    // A slow Mac may have answered while the user was reading:
                    // look again instead of falling back for an updated host.
                    continue
                }
                hostKeyExchangeVerified = false
                expectedHostFingerprint = trusted?.fingerprint
                    ?? VampVisionTrustStore.normalizedFingerprint(endpoint.metadata.publicKeyFingerprint)
                logger.notice("Host did not answer the key request; using the older handshake")
                await eventLogStore.append(EventLogItem(
                    severity: .warning,
                    category: "Trust",
                    message: "\(hostName) runs an older Vamp Sync without the signed key exchange. Update Vamp Sync on that Mac."
                ))
                return nil

            case .rejected(let message):
                await eventLogStore.append(EventLogItem(
                    severity: .warning,
                    category: "Trust",
                    message: "Stopped connecting to \(hostName): \(message)"
                ))
                throw VampVisionConnectError.message(message)
            }
        }
    }

    private func confirmHostWithUser(hostName: String, fingerprint: String?, sessionID: UUID) async throws {
        hostConfirmationAccepted = false
        pendingHostConfirmation = VampVisionPendingHostConfirmation(hostName: hostName, fingerprint: fingerprint)
        defer { pendingHostConfirmation = nil }
        let deadline = Date().addingTimeInterval(300)
        while !hostConfirmationAccepted {
            guard Date() < deadline else {
                throw VampVisionConnectError.message("Pairing was not confirmed in time. Connect again when you can compare the Mac's fingerprint.")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            try ensureStillConnecting(sessionID)
        }
    }

    private func ensureStillConnecting(_ sessionID: UUID) throws {
        guard activeSessionID == sessionID, case .connecting = connectionState else {
            throw CancellationError()
        }
    }

    /// The user compared the fingerprint (or accepted an older Vamp Sync).
    func confirmPendingHost() {
        guard pendingHostConfirmation != nil else { return }
        hostConfirmationAccepted = true
    }

    /// Declines the pending pairing and stops the connection attempt.
    func cancelPendingHostConfirmation() {
        guard let confirmation = pendingHostConfirmation else { return }
        pendingHostConfirmation = nil
        hostConfirmationAccepted = false
        disconnect()
        connectionState = .failed("Connection to \(confirmation.hostName) was cancelled.")
    }

    // MARK: - Trust Store UI Helpers

    func trustedRecord(for endpoint: ResolvedHostEndpoint) -> VampVisionTrustedHost? {
        trustStore.trustedHost(matching: endpoint)
    }

    func forgetTrustedHost(_ endpoint: ResolvedHostEndpoint) {
        trustStore.forget(matching: endpoint)
        trustRevision &+= 1
        if connectedHost?.id == endpoint.id {
            trustedHostFingerprint = nil
        }
        statusBanner = "Forgot the saved identity for \(endpoint.metadata.displayName). The next connection will ask you to confirm its fingerprint."
    }

    // MARK: - Listeners

    private func startSignalingListener(
        signaling: BonjourSignalingService,
        manager: WebRTCSessionManager,
        endpoint: ResolvedHostEndpoint,
        sessionID: UUID
    ) {
        signalingTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await message in signaling.incomingSignalingMessages() {
                    guard !Task.isCancelled else { break }
                    await self.handleSignalingMessage(
                        message,
                        sessionID: sessionID,
                        endpoint: endpoint,
                        manager: manager
                    )
                }
                if !Task.isCancelled, self.activeSessionID == sessionID,
                   case .connecting = self.connectionState {
                    await self.failConnection("The Mac closed the connection before the session was ready.")
                }
            } catch {
                if !Task.isCancelled {
                    await self.failConnection(error.localizedDescription)
                }
            }
        }
    }

    private func handleSignalingMessage(
        _ message: VersionedSignalingMessage,
        sessionID: UUID,
        endpoint: ResolvedHostEndpoint,
        manager: WebRTCSessionManager
    ) async {
        guard activeSessionID == sessionID else { return }
        if let envelopeSessionID = message.envelope.sessionID, envelopeSessionID != sessionID {
            return
        }
        let event = message.envelope.event
        // Until the offer is out, the only event a host has reason to send is
        // its signed key bundle. A host not yet verified cannot steer the session.
        guard offerSentForSessionID == sessionID || event.kind == .hostKeyBundle else {
            logger.debug("Ignoring \(event.kind.rawValue, privacy: .public) before offer")
            return
        }

        switch event {
        case .hostKeyBundle(let bundle):
            guard message.envelope.sender.role == .host else {
                logger.warning("Ignoring hostKeyBundle from non-host sender")
                return
            }
            if let pendingHostKeyNonce, bundle.nonce == pendingHostKeyNonce {
                receivedHostKeyBundle = bundle
            }

        case .answer(let answer):
            guard message.envelope.sender.role == .host else {
                logger.warning("Ignoring answer from non-host sender")
                return
            }
            let claimed = VampVisionTrustStore.normalizedFingerprint(message.envelope.sender.publicKeyFingerprint)
            if let expected = expectedHostFingerprint, !expected.isEmpty {
                guard claimed == expected else {
                    logger.warning("Rejected answer due to host fingerprint mismatch")
                    await failConnection(
                        "This Mac's identity changed since you last connected. If you reinstalled the Mac host, forget the saved Mac and reconnect; otherwise don't proceed."
                    )
                    return
                }
            }
            guard answer.sessionID == sessionID else { return }
            if let echoed = answer.sessionToken,
               let expected = expectedSessionTokenHex,
               echoed != expected {
                await failConnection("Host session token mismatch.")
                return
            }
            if let claimed {
                persistVerifiedIdentity(endpoint: endpoint, sender: message.envelope.sender, fingerprint: claimed)
            }
            do {
                try await manager.applyRemoteAnswer(answer)
                connectedHost = endpoint
                connectionState = .connected(hostName: endpoint.metadata.displayName)
                updateInputControllerAvailability()
                refreshApplicationList()
            } catch {
                await failConnection(error.localizedDescription)
            }

        case .iceCandidate(let candidate):
            guard isAuthenticatedHostSender(message.envelope.sender) else {
                logger.warning("Ignoring iceCandidate from unverified signaling sender")
                return
            }
            guard candidate.sessionID == sessionID else { return }
            try? await manager.addRemoteCandidate(candidate)

        case .sessionReady(let ready):
            guard isAuthenticatedHostSender(message.envelope.sender) else {
                logger.warning("Ignoring sessionReady from unverified signaling sender")
                return
            }
            guard ready.sessionID == sessionID else { return }
            connectedHost = endpoint
            connectionState = .connected(hostName: endpoint.metadata.displayName)
            updateInputControllerAvailability()
            refreshApplicationList()

        case .permissionBlocked(let blocked):
            guard isAuthenticatedHostSender(message.envelope.sender) else { return }
            guard blocked.sessionID == sessionID else { return }
            statusBanner = blocked.reason == .captureFailure
                ? "Host capture failed to start."
                : "Mac host requires Screen Recording permission."

        case .hostBusy:
            guard isAuthenticatedHostSender(message.envelope.sender) else { return }
            let name = endpoint.metadata.displayName
            await failConnection("\(name) is currently busy with another session.")

        default:
            break
        }
    }

    private func persistVerifiedIdentity(
        endpoint: ResolvedHostEndpoint,
        sender: SignalingPeer,
        fingerprint: String
    ) {
        var updated = endpoint
        updated.metadata.hostID = sender.id
        updated.metadata.publicKeyFingerprint = fingerprint
        if let record = trustStore.recordVerifiedIdentity(
            endpoint: updated,
            hostID: sender.id,
            publicKeyFingerprint: fingerprint,
            signedKeyExchange: hostKeyExchangeVerified
        ) {
            trustedHostFingerprint = record.fingerprint
            expectedHostFingerprint = record.fingerprint
            trustRevision &+= 1
        }
    }

    private func isAuthenticatedHostSender(_ sender: SignalingPeer) -> Bool {
        guard sender.role == .host else { return false }
        if let expected = expectedHostFingerprint, !expected.isEmpty {
            return VampVisionTrustStore.normalizedFingerprint(sender.publicKeyFingerprint) == expected
        }
        return true
    }

    private func failConnection(_ message: String) async {
        disconnect()
        connectionState = .failed(message)
    }

    private func clientPeer() -> SignalingPeer {
        SignalingPeer(
            id: clientIdentity.id,
            role: .client,
            displayName: clientIdentity.displayName,
            publicKeyFingerprint: clientIdentity.publicKeyFingerprint
        )
    }

    private func hostPeer(for endpoint: ResolvedHostEndpoint) -> SignalingPeer {
        SignalingPeer(
            id: endpoint.metadata.hostID,
            role: .host,
            displayName: endpoint.metadata.displayName,
            publicKeyFingerprint: endpoint.metadata.publicKeyFingerprint
        )
    }

    private func signalingConnectTimeout(for endpoint: ResolvedHostEndpoint) -> TimeInterval {
        endpoint.metadata.appVersion == "unknown"
            ? RemoteDesktopConstants.manualSignalingConnectTimeout
            : RemoteDesktopConstants.signalingConnectTimeout
    }

    private func startDataChannelListener(manager: WebRTCSessionManager) {
        dataChannelTask = Task { [weak self] in
            guard let self else { return }
            for await envelope in manager.receiveDataMessages() {
                guard !Task.isCancelled else { break }
                self.handleDataChannelEnvelope(envelope)
            }
        }
    }

    private func startDataChannelStateObserver(manager: WebRTCSessionManager, sessionID: UUID) {
        dataChannelStateTask?.cancel()
        dataChannelStateTask = Task { [weak self] in
            guard let self else { return }
            for await state in manager.dataChannelStateUpdates() {
                guard !Task.isCancelled, self.activeSessionID == sessionID else { break }
                guard state == .open else { continue }
                if self.sentControlAuthForSessionID != sessionID,
                   let token = self.expectedSessionTokenHex,
                   let authEnvelope = try? DataChannelEnvelope.controlAuth(
                       ControlChannelAuthMessage(sessionID: sessionID, sessionToken: token)
                   ) {
                    do {
                        try manager.sendDataMessage(authEnvelope)
                        self.sentControlAuthForSessionID = sessionID
                    } catch {
                        self.logger.warning("Failed to send controlAuth on open: \(error.localizedDescription)")
                    }
                }
                self.refreshApplicationList()
                self.startKeepaliveLoop(manager: manager, sessionID: sessionID)
            }
        }
    }

    private func startKeepaliveLoop(manager: WebRTCSessionManager, sessionID: UUID) {
        guard keepaliveTask == nil else { return }
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled, self.activeSessionID == sessionID else { break }
                guard manager.dataChannelState == .open else { continue }
                if let envelope = try? DataChannelEnvelope.ping(PingMessage()) {
                    try? manager.sendDataMessage(envelope)
                }
            }
        }
    }

    private func startVideoFrameListener(manager: WebRTCSessionManager) {
        videoFrameTask = Task { [weak self] in
            guard let self else { return }
            for await frame in manager.receivedVideoFrames() {
                guard !Task.isCancelled else { break }
                self.decoder.decodeAsync(frame)
            }
        }
    }

    private func handleDataChannelEnvelope(_ envelope: DataChannelEnvelope) {
        switch envelope.kind {
        case .applicationList:
            guard let snapshot = try? envelope.decodeApplicationListSnapshot() else { return }
            if (snapshot.offset ?? 0) == 0 {
                applications = snapshot.applications
            } else {
                var merged = applications
                for app in snapshot.applications {
                    if let idx = merged.firstIndex(where: { $0.bundleIdentifier == app.bundleIdentifier }) {
                        merged[idx] = app
                    } else {
                        merged.append(app)
                    }
                }
                applications = merged
            }
            if let nextOffset = snapshot.nextOffset {
                requestApplicationList(offset: nextOffset)
            }
        case .streamTargetSwitch:
            handleStreamTargetSwitchResult(envelope)
        case .hostStatus:
            guard let status = try? envelope.decodeHostStatus() else { return }
            let sessionBlocked = status.sessionMode?.blocksRemoteInput ?? false
            let locked = status.lockState?.blocksRemoteInput ?? false
            let blocked = sessionBlocked || locked
            if blocked != hostBlocksInput {
                hostBlocksInput = blocked
                if blocked, isInputEnabled {
                    isInputEnabled = false
                    statusBanner = locked
                        ? "The Mac is locked; control is disabled."
                        : "The Mac is in View Only mode; control is disabled."
                }
                updateInputControllerAvailability()
            }
        case .ping:
            if let ping = try? envelope.decodePing(),
               let manager = sessionManager,
               let pongEnvelope = try? DataChannelEnvelope.pong(PongMessage(id: ping.id, sentAt: ping.sentAt)) {
                try? manager.sendDataMessage(pongEnvelope)
            }
        case .error:
            if let err = try? envelope.decodeError() {
                statusBanner = err.message
            }
        default:
            break
        }
    }

    private func handleStreamTargetSwitchResult(_ envelope: DataChannelEnvelope) {
        guard let result = try? envelope.decodeStreamTargetSwitchResult() else { return }
        switch result.status {
        case .failed, .rejected:
            if result.status == .failed {
                statusBanner = result.reason ?? "The streamed window closed or could not be targeted."
            }
            streamGeometry = nil
            inputController.setWindow(nil)
            isInputEnabled = false
            updateInputControllerAvailability()
        case .completed:
            guard let width = result.width, let height = result.height, width > 0, height > 0,
                  let scale = result.scaleFactor, scale.isFinite, scale > 0 else { return }
            let geometry = VampVisionStreamGeometry(
                windowID: result.resolvedTarget.identifier,
                pointWidth: Double(width),
                pointHeight: Double(height),
                scaleFactor: scale
            )
            streamGeometry = geometry
            inputController.setWindow(geometry)
            if let reason = result.reason, !reason.isEmpty {
                statusBanner = reason
            }
            updateInputControllerAvailability()
        case .accepted:
            break
        }
    }

    // MARK: - App Streaming Control

    func refreshApplicationList() {
        requestApplicationList(offset: 0)
    }

    private func requestApplicationList(offset: Int?) {
        guard let sessionID = activeSessionID, let manager = sessionManager else { return }
        let request = ApplicationListRequestMessage(
            sessionID: sessionID,
            senderDeviceID: clientIdentity.id,
            offset: offset
        )
        do {
            let envelope = try DataChannelEnvelope.applicationListRequest(request)
            try manager.sendDataMessage(envelope)
        } catch {
            logger.debug("Application list request deferred: \(error.localizedDescription)")
        }
    }

    func focusSpatialTarget(_ target: VampVisionWindowTarget) {
        guard let sessionID = activeSessionID, let manager = sessionManager else { return }
        let changedTarget = activeWindowTarget?.id != target.id
        activeWindowTarget = target
        statusBanner = nil
        if changedTarget {
            // The host streams one window at a time; never keep old input geometry
            // or an enabled control state pointed at a window that is going away.
            setInputEnabled(false)
            streamGeometry = nil
            inputController.setWindow(nil)
        }
        let request = StreamTargetSwitchRequestMessage(
            sessionID: sessionID,
            target: target.streamTarget,
            launchIfNeeded: true,
            senderDeviceID: clientIdentity.id,
            sizingMode: .original
        )
        do {
            let envelope = try DataChannelEnvelope.streamTargetSwitch(request)
            try manager.sendDataMessage(envelope)
            requestKeyframe()
        } catch {
            statusBanner = "Could not switch stream target: \(error.localizedDescription)"
        }
    }

    func requestKeyframe() {
        guard let sessionID = activeSessionID, let manager = sessionManager else { return }
        if let envelope = try? DataChannelEnvelope.requestKeyframe(sessionID: sessionID) {
            try? manager.sendDataMessage(envelope)
        }
    }

    // MARK: - Input Control

    /// Whether the local toggle can currently turn control on.
    var canEnableInput: Bool {
        connectionState.isConnected
            && activeWindowTarget != nil
            && streamGeometry != nil
            && !hostBlocksInput
    }

    func setInputEnabled(_ enabled: Bool) {
        guard enabled else {
            isInputEnabled = false
            updateInputControllerAvailability()
            return
        }
        guard canEnableInput else {
            let reason: String
            if hostBlocksInput {
                reason = "The Mac is in View Only mode or locked; control stays off."
            } else if streamGeometry == nil {
                reason = "Waiting for the Mac to publish the window size before control can start."
            } else {
                reason = "Focus a streamed Mac window before turning on control."
            }
            statusBanner = reason
            isInputEnabled = false
            updateInputControllerAvailability()
            return
        }
        inputError = nil
        isInputEnabled = true
        updateInputControllerAvailability()
    }

    func toggleInput() {
        setInputEnabled(!isInputEnabled)
    }

    private func updateInputControllerAvailability() {
        let enabled = isInputEnabled && canEnableInput
        inputController.setEnabled(enabled)
        if !enabled { isDragLocked = false }
    }

    func updateInputViewSize(_ size: CGSize) {
        inputController.setViewSize(size)
    }

    // Pointer forwarding — every entry point refuses to send unless control is on.
    func click(at viewPoint: CGPoint) {
        guard isInputEnabled else { return }
        inputController.click(at: viewPoint)
    }

    func doubleClick(at viewPoint: CGPoint) {
        guard isInputEnabled else { return }
        inputController.doubleClick(at: viewPoint)
    }

    func pointerMoved(at viewPoint: CGPoint) {
        guard isInputEnabled else { return }
        inputController.pointerMoved(at: viewPoint)
    }

    func pointerEnded() {
        guard isInputEnabled else { return }
        inputController.pointerEnded()
    }

    func rightClick() {
        guard isInputEnabled else { return }
        inputController.rightClickAtLastPointer()
    }

    func toggleDragLock() {
        guard isInputEnabled else { return }
        inputController.toggleDragLockAtLastPointer()
        isDragLocked = inputController.isDragLocked
    }

    func scrollByLines(_ lines: Double) {
        guard isInputEnabled else { return }
        inputController.scrollByLines(lines)
    }

    // Keyboard forwarding.
    func sendTextInput(_ text: String) {
        guard isInputEnabled else { return }
        inputError = nil
        inputController.sendText(text)
    }

    func sendSpecialKey(_ keyCode: UInt16, modifiers: KeyboardModifierFlags = []) {
        guard isInputEnabled else { return }
        inputController.sendKeyPress(keyCode: keyCode, modifiers: modifiers)
    }

    func sendKeyDown(_ keyCode: UInt16, modifiers: KeyboardModifierFlags = []) {
        guard isInputEnabled else { return }
        inputController.sendKeyDown(keyCode: keyCode, modifiers: modifiers)
    }

    func sendKeyUp(_ keyCode: UInt16, modifiers: KeyboardModifierFlags = []) {
        guard isInputEnabled else { return }
        inputController.sendKeyUp(keyCode: keyCode, modifiers: modifiers)
    }

    private static func clientCapabilities() -> HostCapabilityFlags {
        var flags: HostCapabilityFlags = [
            .supportsH264,
            .supportsAppStreaming,
            .supportsVideoFragmentation,
            .supportsSignedKeyExchange
        ]
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
            flags.insert(.supportsHEVC)
        }
        return flags
    }
}
