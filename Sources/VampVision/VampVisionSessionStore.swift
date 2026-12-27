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

/// Coordinates Bonjour discovery, authenticated signaling/WebRTC transport,
/// remote application listing, and spatial window stream targeting on visionOS.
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

    let identityService: CryptoIdentityService
    let clientIdentity: ClientIdentity

    private let browser = BonjourHostDiscoveryBrowser()
    private let eventLogStore = InMemoryEventLogStore()
    private let decoder = VampVisionVideoDecoder()
    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop.vision", category: "SessionStore")

    private var discoveryTask: Task<Void, Never>?
    private var signalingTask: Task<Void, Never>?
    private var dataChannelTask: Task<Void, Never>?
    private var videoFrameTask: Task<Void, Never>?

    private var signalingService: BonjourSignalingService?
    private var peerConnectionProvider: LANPeerConnectionProvider?
    private var sessionManager: WebRTCSessionManager?
    private var activeSessionID: UUID?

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
        videoFrameTask?.cancel()
        videoFrameTask = nil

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

        let sessionID = UUID()
        activeSessionID = sessionID

        let signaling = BonjourSignalingService()
        signaling.identityService = identityService
        signaling.enforceSignedMessages = true
        signaling.localPeer = SignalingPeer(
            id: clientIdentity.id,
            role: .client,
            displayName: clientIdentity.displayName,
            publicKeyFingerprint: clientIdentity.publicKeyFingerprint
        )

        let connectPort: UInt16
        if let tlsPort = endpoint.metadata.secureTLSPort,
           let fingerprint = endpoint.metadata.publicKeyFingerprint,
           !fingerprint.isEmpty {
            signaling.requireTLS = true
            signaling.connectionPIN = fingerprint
            connectPort = tlsPort
        } else {
            signaling.requireTLS = false
            connectPort = endpoint.port
        }

        let provider = LANPeerConnectionProvider()
        provider.setRemoteHost(endpoint.hostname)

        let tokenBytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let sessionTokenHex = tokenBytes.map { String(format: "%02x", $0) }.joined()
        provider.configureTransportSecurity(sessionTokenHex: sessionTokenHex)

        let manager = WebRTCSessionManager(peerConnectionProvider: provider, configuration: .lanDefault)
        manager.configureControlChannelAuth(sessionTokenHex: sessionTokenHex)

        self.signalingService = signaling
        self.peerConnectionProvider = provider
        self.sessionManager = manager

        do {
            try await signaling.connect(host: endpoint.hostname, port: connectPort)
            try await manager.prepareSession(id: sessionID, role: .client)

            var offer = try await manager.createOffer(
                sessionID: sessionID,
                qualityPreset: .balanced,
                displayID: nil
            )
            offer.clientCapabilities = Self.clientCapabilities()
            if let kapkData = endpoint.metadata.keyAgreementPublicKey,
               let recipientKey = try? P256.KeyAgreement.PublicKey(x963Representation: kapkData),
               let sealed = try? SessionTokenSealing.seal(Data(sessionTokenHex.utf8), to: recipientKey) {
                offer.sealedSessionToken = sealed
                offer.sessionToken = nil
            } else {
                offer.sessionToken = sessionTokenHex
            }

            let envelope = SignalingEnvelope(
                protocolVersion: RemoteDesktopConstants.protocolVersion,
                sessionID: sessionID,
                sender: SignalingPeer(
                    id: clientIdentity.id,
                    role: .client,
                    displayName: clientIdentity.displayName,
                    publicKeyFingerprint: clientIdentity.publicKeyFingerprint
                ),
                recipient: SignalingPeer(
                    id: endpoint.metadata.hostID,
                    role: .host,
                    displayName: endpoint.metadata.displayName,
                    publicKeyFingerprint: endpoint.metadata.publicKeyFingerprint
                ),
                event: .offer(offer)
            )
            let message = VersionedSignalingMessage(
                minimumProtocolVersion: 1,
                envelope: envelope
            )

            startSignalingListener(signaling: signaling, manager: manager, endpoint: endpoint)
            startDataChannelListener(manager: manager)
            startVideoFrameListener(manager: manager)

            try await signaling.sendSignalingMessage(message)
            await eventLogStore.append(
                EventLogItem(
                    severity: .info,
                    category: "VampVision",
                    message: "Sent session offer to \(hostName)"
                )
            )
        } catch {
            logger.error("Connection failed for \(hostName): \(error.localizedDescription)")
            disconnect()
            connectionState = .failed(error.localizedDescription)
        }
    }

    // MARK: - Listeners

    private func startSignalingListener(
        signaling: BonjourSignalingService,
        manager: WebRTCSessionManager,
        endpoint: ResolvedHostEndpoint
    ) {
        signalingTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await message in signaling.incomingSignalingMessages() {
                    guard !Task.isCancelled else { break }
                    switch message.envelope.event {
                    case .answer(let answer):
                        try await manager.applyRemoteAnswer(answer)
                        self.connectedHost = endpoint
                        self.connectionState = .connected(hostName: endpoint.metadata.displayName)
                        self.refreshApplicationList()
                    case .iceCandidate(let candidate):
                        try? await manager.addRemoteCandidate(candidate)
                    case .sessionReady:
                        self.connectedHost = endpoint
                        self.connectionState = .connected(hostName: endpoint.metadata.displayName)
                        self.refreshApplicationList()
                    case .permissionBlocked(let blocked):
                        self.statusBanner = blocked.reason == .captureFailure
                            ? "Host capture failed to start."
                            : "Mac host requires Screen Recording permission."
                    case .hostBusy:
                        self.connectionState = .failed("\(endpoint.metadata.displayName) is currently busy with another session.")
                    default:
                        break
                    }
                }
            } catch {
                if !Task.isCancelled {
                    self.connectionState = .failed(error.localizedDescription)
                }
            }
        }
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
            if let result = try? envelope.decodeStreamTargetSwitchResult(),
               result.status == .failed {
                statusBanner = result.reason ?? "The streamed window closed or could not be targeted."
            }
        case .error:
            if let err = try? envelope.decodeError() {
                statusBanner = err.message
            }
        default:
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
        activeWindowTarget = target
        statusBanner = nil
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

    private static func clientCapabilities() -> HostCapabilityFlags {
        var flags: HostCapabilityFlags = [
            .supportsH264,
            .supportsAppStreaming,
            .supportsVideoFragmentation
        ]
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
            flags.insert(.supportsHEVC)
        }
        return flags
    }
}
