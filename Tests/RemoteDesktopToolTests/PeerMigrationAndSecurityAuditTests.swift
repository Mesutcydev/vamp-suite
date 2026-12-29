import XCTest
import CryptoKit
import Foundation
@testable import Permissions
@testable import Discovery
@testable import TransportWebRTC
@testable import SharedModels
@testable import SharedProtocol
@testable import Diagnostics
@testable import InputControl
#if os(macOS)
@testable import HostApp
#endif

// MARK: - Private Mocks (Scoped to Avoid Symbol Collisions)

private final class AuditMockInputService: InputInjectionServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _injectedCount = 0

    var injectedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _injectedCount
    }

    func inject(_ command: InputCommand) async throws {
        lock.withLock { _injectedCount += 1 }
    }

    func perform(_ shortcut: ShortcutCommand) async throws {
        lock.withLock { _injectedCount += 1 }
    }
}

private final class AuditMockWebRTCManager: WebRTCSessionManaging, @unchecked Sendable {
    var connectionState: ConnectionState = .connected
    var peerConnectionState: PeerConnectionState = .connected
    var dataChannelState: DataChannelState = .open
    var mediaChannelReadiness: MediaChannelReadiness {
        MediaChannelReadiness(dataChannelState: .open, videoTrackAttached: true)
    }
    var streamDiagnostics: StreamDiagnostics { StreamDiagnostics() }
    var videoFrameSubscriberCount: Int { 0 }

    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<DataChannelEnvelope>.Continuation] = [:]
    private var sentEnvelopes: [DataChannelEnvelope] = []

    func yieldInbound(_ envelope: DataChannelEnvelope) {
        lock.lock()
        let active = Array(continuations.values)
        lock.unlock()
        for c in active {
            c.yield(envelope)
        }
    }

    func prepareSession(id: UUID, role: WebRTCSessionRole) async throws {}
    func createOffer(sessionID: UUID, qualityPreset: StreamQualityPreset, displayID: String?) async throws -> SessionOfferMessage {
        SessionOfferMessage(sessionID: sessionID, sdp: "mock", requestedDisplayID: displayID, qualityPreset: qualityPreset)
    }
    func applyRemoteOffer(_ message: SessionOfferMessage) async throws -> SessionAnswerMessage {
        SessionAnswerMessage(sessionID: message.sessionID, sdp: "mock", acceptedDisplayID: message.requestedDisplayID)
    }
    func applyRemoteAnswer(_ message: SessionAnswerMessage) async throws {}
    func addRemoteCandidate(_ message: ICECandidateMessage) async throws {}
    func closeSession() async {}
    func sendInputCommand(_ message: InputCommandMessage) async throws {}
    func sendDataMessage(_ message: DataChannelEnvelope) throws {
        lock.lock()
        sentEnvelopes.append(message)
        lock.unlock()
    }
    func configureControlChannelAuth(sessionTokenHex: String?) {}
    func receiveDataMessages() -> AsyncStream<DataChannelEnvelope> {
        AsyncStream { continuation in
            let id = UUID()
            self.lock.lock()
            self.continuations[id] = continuation
            self.lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.lock.lock()
                self?.continuations.removeValue(forKey: id)
                self?.lock.unlock()
            }
        }
    }
    func localICECandidates() -> AsyncStream<ICECandidateMessage> { AsyncStream { $0.finish() } }
    func attachVideoSource(_ source: (any VideoFrameSource)?) {}
    func sendVideoFrame(_ frame: VideoFrameData) throws {}
    func receivedVideoFrames() -> AsyncStream<VideoFrameData> { AsyncStream { $0.finish() } }
    func connectionStateUpdates() -> AsyncStream<ConnectionState> { AsyncStream { $0.finish() } }
    func dataChannelStateUpdates() -> AsyncStream<DataChannelState> { AsyncStream { $0.finish() } }
    func videoChannelStateUpdates() -> AsyncStream<DataChannelState> { AsyncStream { $0.finish() } }
}

private final class AuditAuthMockDataChannel: DataChannelProtocol, @unchecked Sendable {
    let label: String
    var readyState: DataChannelState = .open
    var bufferedAmount: UInt64 = 0
    var sentData: [Data] = []
    private weak var delegate: (any DataChannelDelegate)?

    init(label: String) {
        self.label = label
    }

    func send(_ data: Data) -> Bool {
        sentData.append(data)
        return true
    }

    func close() {
        readyState = .closed
    }

    func setDelegate(_ delegate: any DataChannelDelegate) {
        self.delegate = delegate
    }

    func simulateReceive(_ data: Data) {
        delegate?.dataChannel(self, didReceiveData: data)
    }
}

private final class AuditAuthMockPeerConnection: PeerConnectionProtocol, @unchecked Sendable {
    var localDescription: SessionDescription?
    var remoteDescription: SessionDescription?
    var connectionState: PeerConnectionState = .connected
    var iceConnectionState: ICEConnectionState = .connected
    var iceGatheringState: ICEGatheringState = .complete
    weak var delegate: (any PeerConnectionDelegate)?
    var channels: [String: AuditAuthMockDataChannel] = [:]

    init(delegate: any PeerConnectionDelegate) {
        self.delegate = delegate
    }

    func createOffer(constraints: MediaConstraints?) async throws -> SessionDescription {
        SessionDescription(type: .offer, sdp: "mock-offer")
    }
    func createAnswer(constraints: MediaConstraints?) async throws -> SessionDescription {
        SessionDescription(type: .answer, sdp: "mock-answer")
    }
    func setLocalDescription(_ sdp: SessionDescription) async throws { localDescription = sdp }
    func setRemoteDescription(_ sdp: SessionDescription) async throws { remoteDescription = sdp }
    func addICECandidate(_ candidate: ICECandidate) async throws {}
    func createDataChannel(_ config: DataChannelConfiguration) -> (any DataChannelProtocol)? {
        let ch = AuditAuthMockDataChannel(label: config.label)
        channels[config.label] = ch
        return ch
    }
    func addVideoTrack(_ track: any VideoTrackProtocol) {}
    func removeVideoTrack(_ track: any VideoTrackProtocol) {}
    func close() { connectionState = .closed }
}

private final class AuditAuthMockPeerConnectionProvider: PeerConnectionProviding, @unchecked Sendable {
    var lastConnection: AuditAuthMockPeerConnection?
    func makePeerConnection(
        configuration: WebRTCConfiguration,
        delegate: any PeerConnectionDelegate
    ) throws -> any PeerConnectionProtocol {
        let pc = AuditAuthMockPeerConnection(delegate: delegate)
        lastConnection = pc
        return pc
    }
}

// MARK: - Tests

final class PeerMigrationAndSecurityAuditTests: XCTestCase {

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vamp-security-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeValidFingerprint(_ hexChar: Character) -> String {
        String(repeating: hexChar, count: 64)
    }

    private func makeSessionTokenHex() -> String {
        String(repeating: "ab", count: 32)
    }

    // MARK: - Trusted Peer Store & Crypto Identity

    func testPersistentTrustedPeerStoreNumericEpochRevocationAnd0600Permissions() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PersistentTrustedPeerStore(directory: dir)
        let activePeer = TrustedPeer(
            displayName: "Active iPhone",
            fingerprint: makeValidFingerprint("a"),
            trustedAt: Date(timeIntervalSinceReferenceDate: 750_000_000)
        )
        let revokedPeer = TrustedPeer(
            displayName: "Revoked iPad",
            fingerprint: makeValidFingerprint("b"),
            trustedAt: Date(timeIntervalSinceReferenceDate: 750_000_100)
        )

        try await store.trustPeer(activePeer)
        try await store.trustPeer(revokedPeer)
        try await store.revokePeer(id: revokedPeer.id)

        let fileURL = dir.appendingPathComponent("trusted_peers.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // Verify 0o600 permissions on trusted_peers.json.
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(posix & 0o777, 0o600)

        // Verify numeric Apple-epoch encoding (not ISO-8601 string) in raw JSON.
        let rawData = try Data(contentsOf: fileURL)
        let jsonArray = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawData) as? [[String: Any]])
        XCTAssertEqual(jsonArray.count, 2)
        for entry in jsonArray {
            XCTAssertTrue(entry["trustedAt"] is NSNumber, "trustedAt must encode as numeric Apple-epoch seconds")
        }

        // Reload in a brand-new store instance and confirm revocation is preserved.
        let reloaded = PersistentTrustedPeerStore(directory: dir)
        let trusted = try await reloaded.trustedPeers()
        XCTAssertEqual(trusted.map(\.id), [activePeer.id])
        let activeTrusted = try await reloaded.isTrusted(peerID: activePeer.id)
        let revokedTrusted = try await reloaded.isTrusted(peerID: revokedPeer.id)
        XCTAssertTrue(activeTrusted)
        XCTAssertFalse(revokedTrusted)

        let all = try await reloaded.allPeers()
        XCTAssertEqual(all.count, 2)
        let reloadedRevoked = try XCTUnwrap(all.first(where: { $0.id == revokedPeer.id }))
        XCTAssertTrue(reloadedRevoked.isRevoked)
    }

    #if os(macOS)
    func testCryptoIdentityServiceAtomic0600KeySave() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyURL = dir.appendingPathComponent("test.identity.key")
        let initialData = Data([0x04, 0x11, 0x22, 0x33, 0x44, 0x55])
        try CryptoIdentityService.writeAtomicallyWithPrivatePermissions(initialData, to: keyURL)

        XCTAssertEqual(try Data(contentsOf: keyURL), initialData)
        let attrs1 = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        XCTAssertEqual(((attrs1[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)

        // Atomic overwrite preserves 0o600 and leaves no temporary sibling files.
        let updatedData = Data([0x04, 0xAA, 0xBB, 0xCC, 0xDD])
        try CryptoIdentityService.writeAtomicallyWithPrivatePermissions(updatedData, to: keyURL)

        XCTAssertEqual(try Data(contentsOf: keyURL), updatedData)
        let attrs2 = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        XCTAssertEqual(((attrs2[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)

        let dirContents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(dirContents, ["test.identity.key"])
    }
    #endif

    // MARK: - HostInputCommandRouter View-Only & Lockout Audit

    #if os(macOS)
    private final class AtomicBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        func mutate(_ body: (inout T) -> Void) {
            lock.lock()
            body(&_value)
            lock.unlock()
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return condition()
    }

    func testHostInputCommandRouterBlocksMutationsInViewOnlyAndSandboxedPolicies() async throws {
        let configs: [(label: String, mode: SessionControlMode, policy: MacHostRuntimePolicy)] = [
            ("viewOnly", .viewOnly, MacHostRuntimePolicy(isSandboxedDistribution: false)),
            ("sandboxed", .fullControl, MacHostRuntimePolicy(isSandboxedDistribution: true))
        ]

        for config in configs {
            let sessionID = UUID()
            let deviceID = UUID()
            let tokenHex = makeSessionTokenHex()
            let webrtc = AuditMockWebRTCManager()
            let inputService = AuditMockInputService()
            let eventLog = InMemoryEventLogStore()
            let modeController = await MainActor.run { HostSessionModeController(mode: config.mode) }

            let router = HostInputCommandRouter(
                inputService: inputService,
                webRTCSessionManager: webrtc,
                eventLogStore: eventLog,
                modeProvider: modeController,
                runtimePolicy: config.policy
            )
            router.lockStateProvider = { .unlockedActiveSession }

            let clipboardReadCount = AtomicBox(0)
            let clipboardWriteCount = AtomicBox(0)
            let clipboardAcks = AtomicBox<[ClipboardAckMessage]>([])
            let appCloseCount = AtomicBox(0)
            let fileTransferCount = AtomicBox(0)
            let targetSwitchCount = AtomicBox(0)

            router.onClipboardRequest = { clipboardReadCount.mutate { $0 += 1 } }
            router.onClipboardSync = { _ in clipboardWriteCount.mutate { $0 += 1 } }
            router.onClipboardSyncAck = { ack in clipboardAcks.mutate { $0.append(ack) } }
            router.onApplicationCloseRequest = { _ in appCloseCount.mutate { $0 += 1 } }
            router.onFileTransferMessage = { _ in fileTransferCount.mutate { $0 += 1 } }
            router.onStreamTargetSwitchRequest = { _ in targetSwitchCount.mutate { $0 += 1 } }

            router.startListening(sessionID: sessionID, expectedSessionTokenHex: tokenHex)
            defer { router.stopListening() }

            // Authenticate control channel first.
            let auth = try DataChannelEnvelope.controlAuth(
                ControlChannelAuthMessage(sessionID: sessionID, sessionToken: tokenHex)
            )
            webrtc.yieldInbound(auth)
            try? await Task.sleep(nanoseconds: 50_000_000)

            // 1. clipboardRequest
            let clipReq = try XCTUnwrap(
                try DataChannelEnvelope.clipboardRequest(ClipboardRequestMessage(sessionID: sessionID))
                    .authenticatedV2(using: tokenHex, counter: 1, direction: .clientToHost)
            )
            webrtc.yieldInbound(clipReq)

            // 2. clipboardSync
            let clipSync = try XCTUnwrap(
                try DataChannelEnvelope.clipboardSync(
                    ClipboardSyncMessage(sessionID: sessionID, text: "blocked-paste", source: "client")
                ).authenticatedV2(using: tokenHex, counter: 2, direction: .clientToHost)
            )
            webrtc.yieldInbound(clipSync)

            // 3. applicationClose
            let appClose = try XCTUnwrap(
                try DataChannelEnvelope.applicationCloseRequest(
                    ApplicationCloseRequestMessage(
                        sessionID: sessionID,
                        bundleIdentifier: "com.apple.TextEdit",
                        senderDeviceID: deviceID
                    )
                ).authenticatedV2(using: tokenHex, counter: 3, direction: .clientToHost)
            )
            webrtc.yieldInbound(appClose)

            // 4. fileTransfer (.offer)
            let offer = FileTransferOfferMessage(
                transferID: UUID(),
                sessionID: sessionID,
                senderDeviceID: deviceID,
                fileName: "secret.txt",
                sanitizedFileName: "secret.txt",
                fileSize: 128,
                mimeType: "text/plain",
                uniformTypeIdentifier: "public.plain-text",
                checksum: String(repeating: "0", count: 64),
                totalChunks: 1
            )
            let fileEnv = try XCTUnwrap(
                try DataChannelEnvelope.fileTransfer(.offer(offer), sessionID: sessionID)
                    .authenticatedV2(using: tokenHex, counter: 4, direction: .clientToHost)
            )
            webrtc.yieldInbound(fileEnv)

            // 5. streamTargetSwitch with launchIfNeeded: true
            let launchSwitch = try XCTUnwrap(
                try DataChannelEnvelope.streamTargetSwitch(
                    StreamTargetSwitchRequestMessage(
                        sessionID: sessionID,
                        target: .application("com.apple.Safari"),
                        launchIfNeeded: true,
                        senderDeviceID: deviceID
                    )
                ).authenticatedV2(using: tokenHex, counter: 5, direction: .clientToHost)
            )
            webrtc.yieldInbound(launchSwitch)

            // 6. streamTargetSwitch with resize viewport aspect
            let resizeSwitch = try XCTUnwrap(
                try DataChannelEnvelope.streamTargetSwitch(
                    StreamTargetSwitchRequestMessage(
                        sessionID: sessionID,
                        target: .window("42"),
                        launchIfNeeded: false,
                        senderDeviceID: deviceID,
                        clientViewportAspect: 1.5
                    )
                ).authenticatedV2(using: tokenHex, counter: 6, direction: .clientToHost)
            )
            webrtc.yieldInbound(resizeSwitch)

            let reachedSix = await waitUntil { router.commandsRejected >= 6 }
            XCTAssertTrue(reachedSix, "Expected 6 rejections in \(config.label) mode, got \(router.commandsRejected)")
            XCTAssertEqual(clipboardReadCount.value, 0, "\(config.label) must block clipboardRequest")
            XCTAssertEqual(clipboardWriteCount.value, 0, "\(config.label) must block clipboardSync")
            XCTAssertEqual(clipboardAcks.value.first?.accepted, false, "\(config.label) must nack clipboardSync")
            XCTAssertEqual(appCloseCount.value, 0, "\(config.label) must block applicationClose")
            XCTAssertEqual(fileTransferCount.value, 0, "\(config.label) must block fileTransfer")
            XCTAssertEqual(targetSwitchCount.value, 0, "\(config.label) must block app launch and window resize")

            // 7. Pure view-only window target switch (launchIfNeeded: false, no resize) remains allowed.
            let viewOnlySwitch = try XCTUnwrap(
                try DataChannelEnvelope.streamTargetSwitch(
                    StreamTargetSwitchRequestMessage(
                        sessionID: sessionID,
                        target: .window("42"),
                        launchIfNeeded: false,
                        senderDeviceID: deviceID
                    )
                ).authenticatedV2(using: tokenHex, counter: 7, direction: .clientToHost)
            )
            webrtc.yieldInbound(viewOnlySwitch)
            let allowedSwitch = await waitUntil { targetSwitchCount.value == 1 }
            XCTAssertTrue(allowedSwitch, "\(config.label) should still allow non-launching, non-resizing window viewing")
        }
    }

    func testHostInputCommandRouterRejectedUnlockAttemptsDoNotExtendLockoutWindow() async throws {
        let sessionID = UUID()
        let tokenHex = makeSessionTokenHex()
        let webrtc = AuditMockWebRTCManager()
        let inputService = AuditMockInputService()
        let eventLog = InMemoryEventLogStore()
        let modeController = await MainActor.run { HostSessionModeController(mode: .fullControl) }

        let router = HostInputCommandRouter(
            inputService: inputService,
            webRTCSessionManager: webrtc,
            eventLogStore: eventLog,
            modeProvider: modeController,
            runtimePolicy: MacHostRuntimePolicy(isSandboxedDistribution: false)
        )
        router.lockStateProvider = { .lockedOrLoginWindow }
        router.remoteUnlockEnabled = { true }

        let unlockCalls = AtomicBox(0)
        router.onUnlockPassword = { _ in
            unlockCalls.mutate { $0 += 1 }
        }

        router.startListening(sessionID: sessionID, expectedSessionTokenHex: tokenHex)
        defer { router.stopListening() }

        let auth = try DataChannelEnvelope.controlAuth(
            ControlChannelAuthMessage(sessionID: sessionID, sessionToken: tokenHex)
        )
        webrtc.yieldInbound(auth)
        try? await Task.sleep(nanoseconds: 50_000_000)

        // First 5 unlock attempts succeed within the 30-second window.
        for counter in UInt64(1)...UInt64(5) {
            let env = try XCTUnwrap(
                try DataChannelEnvelope.unlockPassword(
                    UnlockPasswordMessage(sessionID: sessionID, password: "wrong-\(counter)")
                ).authenticatedV2(using: tokenHex, counter: counter, direction: .clientToHost)
            )
            webrtc.yieldInbound(env)
        }

        let gotFive = await waitUntil { unlockCalls.value == 5 }
        XCTAssertTrue(gotFive)

        func readPrivateLastUnlockDate(_ target: HostInputCommandRouter) -> Date? {
            for child in Mirror(reflecting: target).children where child.label == "_lastUnlockAttemptAt" {
                return child.value as? Date
            }
            return nil
        }

        let timestampAfterFifth = try XCTUnwrap(readPrivateLastUnlockDate(router))

        // Wait briefly so any erroneous timestamp refresh would produce a strictly newer Date.
        try? await Task.sleep(nanoseconds: 80_000_000)

        // Attempts 6 and 7 are rejected by the 30s lockout and must NOT advance _lastUnlockAttemptAt.
        for counter in UInt64(6)...UInt64(7) {
            let env = try XCTUnwrap(
                try DataChannelEnvelope.unlockPassword(
                    UnlockPasswordMessage(sessionID: sessionID, password: "rejected-\(counter)")
                ).authenticatedV2(using: tokenHex, counter: counter, direction: .clientToHost)
            )
            webrtc.yieldInbound(env)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(unlockCalls.value, 5, "Attempts beyond 5 in 30s must be rejected")
        let timestampAfterRejected = try XCTUnwrap(readPrivateLastUnlockDate(router))
        XCTAssertEqual(
            timestampAfterRejected,
            timestampAfterFifth,
            "Rejected unlock attempts must not extend the 30-second lockout window"
        )
    }
    #endif

    // MARK: - ConnectionRateLimiter

    func testConnectionRateLimiterCapsTrackedIPCountAt4096WithOldestEviction() {
        XCTAssertEqual(ConnectionSecurity.ConnectionRateLimiter.defaultMaxTrackedIPs, 4096)

        // Deterministic oldest-entry eviction test with small cap.
        let smallLimiter = ConnectionSecurity.ConnectionRateLimiter(
            maxAttempts: 2,
            windowSeconds: 120,
            maxTrackedIPs: 4
        )
        XCTAssertTrue(smallLimiter.shouldAllow(ip: "10.0.0.1"))
        XCTAssertTrue(smallLimiter.shouldAllow(ip: "10.0.0.1"))
        XCTAssertFalse(smallLimiter.shouldAllow(ip: "10.0.0.1")) // Exhausted budget
        XCTAssertTrue(smallLimiter.shouldAllow(ip: "10.0.0.2"))
        XCTAssertTrue(smallLimiter.shouldAllow(ip: "10.0.0.3"))
        XCTAssertTrue(smallLimiter.shouldAllow(ip: "10.0.0.4"))
        XCTAssertEqual(smallLimiter.trackedIPCount, 4)

        // Adding a 5th IP evicts the oldest entry (10.0.0.1), keeping count capped at 4.
        XCTAssertTrue(smallLimiter.shouldAllow(ip: "10.0.0.5"))
        XCTAssertEqual(smallLimiter.trackedIPCount, 4)
        // Because 10.0.0.1 was evicted, a fresh attempt is allowed again.
        XCTAssertTrue(smallLimiter.shouldAllow(ip: "10.0.0.1"))
        XCTAssertEqual(smallLimiter.trackedIPCount, 4)

        // Default 4096 cap under IP rotation pressure.
        let defaultLimiter = ConnectionSecurity.ConnectionRateLimiter(maxAttempts: 5, windowSeconds: 300)
        for index in 0..<4200 {
            let third = (index / 256) % 256
            let fourth = index % 256
            _ = defaultLimiter.shouldAllow(ip: "198.18.\(third).\(fourth)")
        }
        XCTAssertEqual(defaultLimiter.trackedIPCount, 4096)
    }

    // MARK: - DataChannelEnvelope v2 Direction Binding & BinaryHotPathCodec

    func testDataChannelEnvelopeV2DirectionBindingRejectsReflectionAndRetainsV1Fallback() throws {
        let sessionID = UUID()
        let tokenHex = makeSessionTokenHex()
        let base = try DataChannelEnvelope.clipboardRequest(ClipboardRequestMessage(sessionID: sessionID))

        XCTAssertNotEqual(
            base.authenticatedBytesV2(direction: .clientToHost),
            base.authenticatedBytesV2(direction: .hostToClient)
        )

        let v2ClientToHost = try XCTUnwrap(
            base.authenticatedV2(using: tokenHex, counter: 1, direction: .clientToHost)
        )
        XCTAssertEqual(v2ClientToHost.authVersion, 2)
        XCTAssertTrue(v2ClientToHost.hasValidAuthentication(sessionTokenHex: tokenHex, expectedDirection: .clientToHost))
        XCTAssertFalse(
            v2ClientToHost.hasValidAuthentication(sessionTokenHex: tokenHex, expectedDirection: .hostToClient),
            "Cross-direction reflection must be rejected for v2 envelopes"
        )

        // Wire round-trip preserves v2 auth version and direction verification.
        let decodedV2 = try DataChannelEnvelope.wireDecode(try v2ClientToHost.wireEncode())
        XCTAssertEqual(decodedV2.authVersion, 2)
        XCTAssertTrue(decodedV2.hasValidAuthentication(sessionTokenHex: tokenHex, expectedDirection: .clientToHost))
        XCTAssertFalse(decodedV2.hasValidAuthentication(sessionTokenHex: tokenHex, expectedDirection: .hostToClient))

        // Legacy v1 authentication still validates as fallback.
        let v1Envelope = try XCTUnwrap(base.authenticated(using: tokenHex, counter: 2))
        XCTAssertNil(v1Envelope.authVersion)
        XCTAssertTrue(v1Envelope.hasValidAuthentication(sessionTokenHex: tokenHex))
        XCTAssertTrue(v1Envelope.hasValidAuthentication(sessionTokenHex: tokenHex, expectedDirection: .clientToHost))
    }

    func testBinaryHotPathCodecRoundTripAudioInputAndAuthenticatedFileChunk() throws {
        let sessionID = UUID()
        let deviceID = UUID()
        let tokenHex = makeSessionTokenHex()

        // 0x04 Audio
        let audio = AudioFrameMessage(
            frameID: 99,
            sampleTime: 12.345,
            audioData: Data([0xDE, 0xAD, 0xBE, 0xEF, 0x42]),
            sampleRate: 48_000,
            channelCount: 2,
            codec: "opus"
        )
        let encodedAudio = try BinaryHotPathCodec.encodeAudioFrame(audio, sessionID: sessionID)
        let decodedAudio = try BinaryHotPathCodec.decodeAudioFrame(encodedAudio)
        XCTAssertEqual(decodedAudio.sessionID, sessionID)
        XCTAssertEqual(decodedAudio.message, audio)
        XCTAssertEqual(BinaryHotPathTag.audio.rawValue, 0x04)

        // 0x05 Input
        let inputMsg = InputCommandMessage(
            sessionID: sessionID,
            command: .pointerMove(PointerMoveCommand(location: DesktopPoint(x: 400, y: 300), displayID: "1", isAbsolute: true))
        )
        let signedInput = try XCTUnwrap(
            try DataChannelEnvelope.inputCommand(inputMsg)
                .authenticatedV2(using: tokenHex, counter: 5, direction: .clientToHost)
        )
        let encodedInput = try BinaryHotPathCodec.encodeInputEnvelope(signedInput)
        let decodedInput = try BinaryHotPathCodec.decodeInputEnvelope(encodedInput)
        XCTAssertEqual(decodedInput.kind, .inputCommand)
        XCTAssertEqual(decodedInput.sessionID, sessionID)
        XCTAssertEqual(decodedInput.authVersion, 2)
        XCTAssertEqual(decodedInput.authCounter, 5)
        XCTAssertTrue(decodedInput.hasValidAuthentication(sessionTokenHex: tokenHex, expectedDirection: .clientToHost))
        XCTAssertFalse(decodedInput.hasValidAuthentication(sessionTokenHex: tokenHex, expectedDirection: .hostToClient))
        XCTAssertEqual(try decodedInput.decodeInputCommand(), inputMsg)
        XCTAssertEqual(BinaryHotPathTag.input.rawValue, 0x05)

        // 0x06 Authenticated File Chunk
        let rawPayload = Data([0x01, 0x02, 0x03, 0x04, 0xAA, 0xBB, 0xCC])
        let chunk = FileTransferChunkMessage(
            transferID: UUID(),
            sessionID: sessionID,
            senderDeviceID: deviceID,
            fileName: "report.bin",
            sanitizedFileName: "report.bin",
            fileSize: Int64(rawPayload.count),
            checksum: makeValidFingerprint("c"),
            createdAt: Date(),
            chunkIndex: 0,
            totalChunks: 1,
            byteOffset: 0,
            chunkChecksum: makeValidFingerprint("d"),
            data: rawPayload
        )
        let encodedChunk = try BinaryHotPathCodec.encodeFileChunk(
            chunk,
            sessionID: sessionID,
            sessionTokenHex: tokenHex,
            counter: 7,
            direction: .clientToHost
        )
        let decodedChunkFrame = try BinaryHotPathCodec.decodeFileChunk(encodedChunk)
        XCTAssertEqual(decodedChunkFrame.sessionID, sessionID)
        XCTAssertEqual(decodedChunkFrame.chunk.transferID, chunk.transferID)
        XCTAssertEqual(decodedChunkFrame.chunk.data, rawPayload)
        XCTAssertEqual(decodedChunkFrame.authCounter, 7)
        XCTAssertEqual(decodedChunkFrame.authVersion, 2)
        XCTAssertTrue(BinaryHotPathCodec.verifyFileChunkAuthentication(
            decodedChunkFrame,
            sessionTokenHex: tokenHex,
            expectedDirection: .clientToHost
        ))
        XCTAssertFalse(BinaryHotPathCodec.verifyFileChunkAuthentication(
            decodedChunkFrame,
            sessionTokenHex: tokenHex,
            expectedDirection: .hostToClient
        ))
        XCTAssertEqual(BinaryHotPathTag.fileChunk.rawValue, 0x06)

        // Tampering raw chunk bytes fails authentication.
        var tamperedBytes = encodedChunk
        tamperedBytes[tamperedBytes.count - 1] ^= 0xFF
        let tamperedFrame = try BinaryHotPathCodec.decodeFileChunk(tamperedBytes)
        XCTAssertFalse(BinaryHotPathCodec.verifyFileChunkAuthentication(
            tamperedFrame,
            sessionTokenHex: tokenHex,
            expectedDirection: .clientToHost
        ))
    }

    // MARK: - LegacyPlaintextTokenTelemetry

    func testLegacyPlaintextTokenTelemetryIncrementsCounterOnFallback() {
        SessionTokenSealing.resetLegacyPlaintextTokenTelemetry()
        defer { SessionTokenSealing.resetLegacyPlaintextTokenTelemetry() }

        let initial = SessionTokenSealing.legacyPlaintextTokenTelemetry
        XCTAssertEqual(initial.fallbackCount, 0)
        XCTAssertNil(initial.lastFallbackAt)

        let first = SessionTokenSealing.recordLegacyPlaintextTokenFallback(peerDescription: "legacy-client-1")
        let second = SessionTokenSealing.recordLegacyPlaintextTokenFallback(peerDescription: "legacy-client-2")

        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 2)

        let snapshot = SessionTokenSealing.legacyPlaintextTokenTelemetry
        XCTAssertEqual(snapshot.fallbackCount, 2)
        XCTAssertNotNil(snapshot.lastFallbackAt)
    }

    // MARK: - HostBrowserControlService Host Header Validation

    #if os(macOS)
    func testHostBrowserControlServiceRejectsNilAndEmptyHostHeader() {
        XCTAssertFalse(HostBrowserControlService.isAllowedHostHeader(nil, extraAllowed: []))
        XCTAssertFalse(HostBrowserControlService.isAllowedHostHeader("", extraAllowed: []))
        XCTAssertFalse(HostBrowserControlService.isAllowedHostHeader("   ", extraAllowed: []))
        XCTAssertTrue(HostBrowserControlService.isAllowedHostHeader("127.0.0.1:9475", extraAllowed: []))
    }
    #endif

    // MARK: - WebRTCSessionManager Centralized Control-Channel Auth

    func testWebRTCSessionManagerCentralizedAuthRejectsUnauthenticatedAndTamperedEnvelopes() async throws {
        let provider = AuditAuthMockPeerConnectionProvider()
        let manager = WebRTCSessionManager(peerConnectionProvider: provider)
        let sessionID = UUID()
        let tokenHex = makeSessionTokenHex()

        try await manager.prepareSession(id: sessionID, role: .host)
        XCTAssertFalse(manager.isControlChannelAuthActive)

        manager.configureControlChannelAuth(sessionTokenHex: tokenHex)
        XCTAssertTrue(manager.isControlChannelAuthActive)

        let controlChannel = try XCTUnwrap(provider.lastConnection?.channels["control"])
        let stream = manager.receiveDataMessages()

        final class EnvelopeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [DataChannelEnvelope] = []
            func append(_ env: DataChannelEnvelope) { lock.withLock { items.append(env) } }
            func snapshot() -> [DataChannelEnvelope] { lock.withLock { items } }
        }
        let receivedBox = EnvelopeBox()
        let consumer = Task {
            for await env in stream {
                receivedBox.append(env)
                break
            }
        }
        defer { consumer.cancel() }

        // Give the consumer task a tick to register its continuation.
        try? await Task.sleep(nanoseconds: 30_000_000)

        let inputMessage = InputCommandMessage(
            sessionID: sessionID,
            command: .text(TextInputCommand(text: "hello"))
        )
        let unsigned = try DataChannelEnvelope.inputCommand(inputMessage)

        // 1. Unauthenticated envelope is rejected centrally.
        controlChannel.simulateReceive(try unsigned.wireEncode())
        XCTAssertEqual(manager.inboundControlAuthRejectionCount, 1)
        XCTAssertEqual(manager.lastInboundControlAuthRejectionReason, .invalidMAC)

        // 2. Tampered MAC is rejected centrally.
        var tampered = try XCTUnwrap(unsigned.authenticatedV2(using: tokenHex, counter: 1, direction: .clientToHost))
        if var tag = tampered.authTag, !tag.isEmpty {
            tag[0] ^= 0xFF
            tampered.authTag = tag
        }
        controlChannel.simulateReceive(try tampered.wireEncode())
        XCTAssertEqual(manager.inboundControlAuthRejectionCount, 2)
        XCTAssertEqual(manager.lastInboundControlAuthRejectionReason, .invalidMAC)

        // 3. Cross-direction reflected v2 envelope (.hostToClient sent to .host) is rejected centrally.
        let reflected = try XCTUnwrap(unsigned.authenticatedV2(using: tokenHex, counter: 1, direction: .hostToClient))
        controlChannel.simulateReceive(try reflected.wireEncode())
        XCTAssertEqual(manager.inboundControlAuthRejectionCount, 3)
        XCTAssertEqual(manager.lastInboundControlAuthRejectionReason, .invalidMAC)

        // 4. Valid client->host v2 envelope passes centralized verification and reaches subscribers.
        let valid = try XCTUnwrap(unsigned.authenticatedV2(using: tokenHex, counter: 1, direction: .clientToHost))
        controlChannel.simulateReceive(try valid.wireEncode())

        // 5. Replaying counter 1 is rejected centrally as non-monotonic.
        controlChannel.simulateReceive(try valid.wireEncode())
        XCTAssertEqual(manager.inboundControlAuthRejectionCount, 4)
        XCTAssertEqual(manager.lastInboundControlAuthRejectionReason, .nonMonotonicCounter)

        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if receivedBox.snapshot().count == 1 { break }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }

        let delivered = receivedBox.snapshot()
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first?.authCounter, 1)
    }
}
