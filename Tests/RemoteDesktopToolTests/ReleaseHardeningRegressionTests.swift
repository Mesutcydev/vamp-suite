#if os(macOS)
import Foundation
import XCTest
@testable import Discovery
@testable import HostApp
@testable import InputControl
@testable import Permissions
@testable import SharedModels
@testable import SharedProtocol
@testable import TransportWebRTC

/// Regression tests verifying all critical P0 & P1 release-hardening fixes.
final class ReleaseHardeningRegressionTests: XCTestCase {

    // MARK: - Helpers

    private final class RecordingSessionManager: WebRTCSessionManaging, @unchecked Sendable {
        var connectionState: ConnectionState = .connected
        var peerConnectionState: PeerConnectionState = .connected
        var dataChannelState: DataChannelState = .open
        var mediaChannelReadiness = MediaChannelReadiness(
            dataChannelState: .open,
            videoTrackAttached: true,
            audioTrackAttached: false
        )
        var streamDiagnostics = StreamDiagnostics()
        var videoFrameSubscriberCount: Int = 0
        var usesBinaryHotPathFraming: Bool = false
        var usesControlChannelAuthV2: Bool = false

        private let lock = NSLock()
        private var continuation: AsyncStream<DataChannelEnvelope>.Continuation?
        private var pending: [DataChannelEnvelope] = []
        private var sentEnvelopes: [DataChannelEnvelope] = []
        private var _lastReportedClientLossPermille: Int = 0

        var lastReportedClientLossPermille: Int {
            lock.withLock { _lastReportedClientLossPermille }
        }

        func recordClientLossReport(_ permille: Int) {
            lock.withLock { _lastReportedClientLossPermille = permille }
        }

        func snapshotSent() -> [DataChannelEnvelope] {
            lock.withLock { sentEnvelopes }
        }

        func clearSent() {
            lock.withLock { sentEnvelopes.removeAll() }
        }

        func emit(_ envelope: DataChannelEnvelope) {
            let cont = lock.withLock { () -> AsyncStream<DataChannelEnvelope>.Continuation? in
                if let continuation { return continuation }
                pending.append(envelope)
                return nil
            }
            cont?.yield(envelope)
        }

        func prepareSession(id: UUID, role: WebRTCSessionRole) async throws {}
        func createOffer(sessionID: UUID, qualityPreset: StreamQualityPreset, displayID: String?) async throws -> SessionOfferMessage {
            SessionOfferMessage(sessionID: sessionID, sdp: "", qualityPreset: qualityPreset)
        }
        func applyRemoteOffer(_ message: SessionOfferMessage) async throws -> SessionAnswerMessage {
            SessionAnswerMessage(sessionID: message.sessionID, sdp: "")
        }
        func applyRemoteAnswer(_ message: SessionAnswerMessage) async throws {}
        func addRemoteCandidate(_ message: ICECandidateMessage) async throws {}
        func closeSession() async {}
        func sendInputCommand(_ message: InputCommandMessage) async throws {}
        func sendDataMessage(_ message: DataChannelEnvelope) throws {
            lock.withLock { sentEnvelopes.append(message) }
        }
        func configureControlChannelAuth(sessionTokenHex: String?) {}
        func receiveDataMessages() -> AsyncStream<DataChannelEnvelope> {
            AsyncStream { cont in
                let queued = lock.withLock { () -> [DataChannelEnvelope] in
                    continuation = cont
                    let items = pending
                    pending.removeAll()
                    return items
                }
                queued.forEach { cont.yield($0) }
            }
        }
        func localICECandidates() -> AsyncStream<ICECandidateMessage> {
            AsyncStream { $0.finish() }
        }
        func attachVideoSource(_ source: (any VideoFrameSource)?) {}
        func sendVideoFrame(_ frame: VideoFrameData) throws {}
        func receivedVideoFrames() -> AsyncStream<VideoFrameData> {
            AsyncStream { $0.finish() }
        }
        func connectionStateUpdates() -> AsyncStream<ConnectionState> {
            AsyncStream { $0.yield(.connected) }
        }
        func dataChannelStateUpdates() -> AsyncStream<DataChannelState> {
            AsyncStream { $0.yield(.open) }
        }
        func videoChannelStateUpdates() -> AsyncStream<DataChannelState> {
            AsyncStream { $0.finish() }
        }
    }

    private func makeTokenHex() -> String {
        ConnectionSecurity.tokenToHex(ConnectionSecurity.generateSessionToken())
    }

    private func makeFingerprint(_ byte: UInt8) -> String {
        String(repeating: String(format: "%02x", byte), count: 32)
    }

    @MainActor
    private func waitForCondition(timeout: TimeInterval = 1.5, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    // MARK: - 1. P0: .ping -> .pong + loss reporting

    @MainActor
    func testPingPongAndLossReportingBehavior() async throws {
        let sessionManager = RecordingSessionManager()
        let router = HostInputCommandRouter(
            inputService: RecordingInputInjectionService(),
            webRTCSessionManager: sessionManager,
            eventLogStore: RecordingEventLogStore(),
            modeProvider: HostSessionModeController(mode: .fullControl)
        )
        defer { router.stopListening() }

        let sessionID = UUID()
        let token = makeTokenHex()
        router.startListening(sessionID: sessionID, expectedSessionTokenHex: token)

        // Pre-auth ping must be dropped (no pong, no loss recorded).
        let preAuthPing = try DataChannelEnvelope.ping(PingMessage(lossPermille: 123))
        XCTAssertNil(preAuthPing.sessionID)
        XCTAssertNil(preAuthPing.authTag)
        sessionManager.emit(preAuthPing)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(sessionManager.snapshotSent().isEmpty)
        XCTAssertEqual(sessionManager.lastReportedClientLossPermille, 0)

        // Authenticate control channel.
        let handshake = try DataChannelEnvelope.controlAuth(
            ControlChannelAuthMessage(sessionID: sessionID, sessionToken: token)
        )
        sessionManager.emit(handshake)

        // Standard unsigned ping (sessionID == nil, authTag == nil) succeeds & records loss.
        let pingID = UUID()
        let standardPing = try DataChannelEnvelope.ping(PingMessage(id: pingID, lossPermille: 42))
        XCTAssertNil(standardPing.sessionID)
        XCTAssertNil(standardPing.authTag)
        sessionManager.emit(standardPing)

        let gotPong = await waitForCondition {
            sessionManager.snapshotSent().contains(where: { $0.kind == .pong })
        }
        XCTAssertTrue(gotPong, "Authenticated unsigned ping must emit pong")
        let pong = try XCTUnwrap(sessionManager.snapshotSent().first(where: { $0.kind == .pong })?.decodePong())
        XCTAssertEqual(pong.id, pingID)
        XCTAssertEqual(sessionManager.lastReportedClientLossPermille, 42)

        // Explicit mismatched sessionID must be dropped.
        sessionManager.clearSent()
        var mismatchedPing = try DataChannelEnvelope.ping(PingMessage(lossPermille: 99))
        mismatchedPing.sessionID = UUID()
        sessionManager.emit(mismatchedPing)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(sessionManager.snapshotSent().isEmpty)
        XCTAssertEqual(sessionManager.lastReportedClientLossPermille, 42)

        // Tampered signed ping must be dropped.
        var tamperedSignedPing = try XCTUnwrap(
            try DataChannelEnvelope.ping(PingMessage(lossPermille: 77))
                .authenticated(using: token, counter: 1)
        )
        tamperedSignedPing.payload.append(0x55)
        sessionManager.emit(tamperedSignedPing)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(sessionManager.snapshotSent().isEmpty)
        XCTAssertEqual(sessionManager.lastReportedClientLossPermille, 42)

        // Valid signed ping succeeds and updates loss.
        let validSignedID = UUID()
        let validSignedPing = try XCTUnwrap(
            try DataChannelEnvelope.ping(PingMessage(id: validSignedID, lossPermille: 88))
                .authenticated(using: token, counter: 2)
        )
        sessionManager.emit(validSignedPing)
        let gotSignedPong = await waitForCondition {
            sessionManager.snapshotSent().contains(where: { $0.kind == .pong })
        }
        XCTAssertTrue(gotSignedPong, "Valid signed ping must emit pong")
        let signedPong = try XCTUnwrap(sessionManager.snapshotSent().first(where: { $0.kind == .pong })?.decodePong())
        XCTAssertEqual(signedPong.id, validSignedID)
        XCTAssertEqual(sessionManager.lastReportedClientLossPermille, 88)
    }

    // MARK: - 2. P1: AuthV2 requireV2 + expectedDirection + extreme timestamp overflow

    func testAuthV2RequireV2DirectionAndExtremeTimestampSafety() throws {
        let token = makeTokenHex()
        let sessionID = UUID()
        let base = try DataChannelEnvelope.inputCommand(
            InputCommandMessage(sessionID: sessionID, command: .text(TextInputCommand(text: "auth-v2")))
        )

        // Legacy v1 envelope is accepted when requireV2 == false, rejected when requireV2 == true.
        let v1 = try XCTUnwrap(base.authenticated(using: token, counter: 1))
        XCTAssertNil(v1.authVersion)
        XCTAssertTrue(v1.hasValidAuthentication(sessionTokenHex: token, requireV2: false))
        XCTAssertFalse(v1.hasValidAuthentication(sessionTokenHex: token, requireV2: true))

        // V2 envelope enforces expectedDirection.
        let hostToClient = try XCTUnwrap(base.authenticatedV2(using: token, counter: 2, direction: .hostToClient))
        XCTAssertTrue(hostToClient.hasValidAuthentication(
            sessionTokenHex: token,
            expectedDirection: .hostToClient,
            requireV2: true
        ))
        XCTAssertFalse(hostToClient.hasValidAuthentication(
            sessionTokenHex: token,
            expectedDirection: .clientToHost,
            requireV2: true
        ))

        // Extreme finite Date must not trap/overflow and must fail signing/verification cleanly.
        var extremeEnvelope = base
        extremeEnvelope.timestamp = Date(timeIntervalSince1970: 1e20)
        XCTAssertNil(extremeEnvelope.authenticatedV2(using: token, counter: 3, direction: .clientToHost))
        extremeEnvelope.authVersion = 2
        extremeEnvelope.authCounter = 3
        extremeEnvelope.authTag = Data(repeating: 0xAA, count: 32)
        XCTAssertFalse(extremeEnvelope.hasValidAuthentication(
            sessionTokenHex: token,
            expectedDirection: .clientToHost,
            requireV2: true
        ))
        XCTAssertFalse(extremeEnvelope.hasAcceptableTimestamp)
    }

    // MARK: - 3. P1: WebRTCSessionManager fail-closed & session reset

    func testWebRTCSessionManagerFailClosedAndReset() async throws {
        let provider = MockPeerConnectionProvider()
        let manager = WebRTCSessionManager(peerConnectionProvider: provider)
        XCTAssertFalse(manager.allowsUnauthenticatedTransportForTesting)

        let sessionID = UUID()
        try await manager.prepareSession(id: sessionID, role: .host)
        manager.usesControlChannelAuthV2 = true
        manager.usesBinaryHotPathFraming = true

        // Inbound auth-required envelope with nil token must fail closed.
        let connection = try XCTUnwrap(provider.lastCreatedConnection)
        let controlChannel = try XCTUnwrap(connection.dataChannels[DataChannelConfiguration.controlChannel.label])
        let unsignedInput = try DataChannelEnvelope.inputCommand(
            InputCommandMessage(sessionID: sessionID, command: .text(TextInputCommand(text: "blocked")))
        )
        controlChannel.simulateReceive(try unsignedInput.wireEncode())
        XCTAssertEqual(manager.inboundControlAuthRejectionCount, 1)

        // closeSession() calls snapshotAndResetSession(), resetting negotiated flags to false.
        await manager.closeSession()
        XCTAssertFalse(manager.usesControlChannelAuthV2)
        XCTAssertFalse(manager.usesBinaryHotPathFraming)
    }

    // MARK: - 4. P1: SessionSnapshotMessage.replayFloorSequence

    func testSessionSnapshotMessageReplayFloorSequenceBackwardCompatibilityAndRoundTrip() throws {
        let sessionID = UUID()
        // Omitted replayFloorSequence decodes as nil for backward compatibility.
        let legacyJSON = """
        {
          "sessionID": "\(sessionID.uuidString)",
          "sessionState": "running",
          "lastJournalSequence": 42,
          "terminals": []
        }
        """
        let legacy = try JSONDecoder().decode(SessionSnapshotMessage.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.sessionID, sessionID)
        XCTAssertEqual(legacy.lastJournalSequence, 42)
        XCTAssertNil(legacy.replayFloorSequence)

        // Present replayFloorSequence round-trips identically.
        let modern = SessionSnapshotMessage(
            sessionID: sessionID,
            sessionState: "detached",
            lastJournalSequence: 120,
            terminals: [],
            replayFloorSequence: 75
        )
        let encoded = try JSONEncoder().encode(modern)
        let decoded = try JSONDecoder().decode(SessionSnapshotMessage.self, from: encoded)
        XCTAssertEqual(decoded, modern)
        XCTAssertEqual(decoded.replayFloorSequence, 75)
    }

    // MARK: - 5. P1: VideoFrameReassembler global byte ceiling

    func testVideoFrameReassemblerGlobalByteCeilingEvictsOldestAssemblies() throws {
        let reassembler = VideoFrameReassembler(maxInFlightBytes: 200)
        XCTAssertEqual(reassembler.inFlightByteCount, 0)

        // Sequence 1: 120 total bytes (60 received in fragment 0)
        let frag1 = VideoFrameFragment(
            sequenceNumber: 1,
            fragmentIndex: 0,
            fragmentCount: 2,
            totalByteCount: 120,
            payload: Data(repeating: 0x11, count: 60)
        )
        XCTAssertNil(try reassembler.ingest(frag1.wireEncode()))
        XCTAssertEqual(reassembler.inFlightByteCount, 60)

        // Sequence 2: 120 total bytes (90 received -> 60 + 90 = 150 <= 200)
        let frag2 = VideoFrameFragment(
            sequenceNumber: 2,
            fragmentIndex: 0,
            fragmentCount: 2,
            totalByteCount: 120,
            payload: Data(repeating: 0x22, count: 90)
        )
        XCTAssertNil(try reassembler.ingest(frag2.wireEncode()))
        XCTAssertEqual(reassembler.inFlightByteCount, 150)

        // Sequence 3: 80 bytes -> exceeds 200, must evict oldest (sequence 1) so inFlight = 90 + 80 = 170 <= 200.
        let frag3 = VideoFrameFragment(
            sequenceNumber: 3,
            fragmentIndex: 0,
            fragmentCount: 2,
            totalByteCount: 120,
            payload: Data(repeating: 0x33, count: 80)
        )
        XCTAssertNil(try reassembler.ingest(frag3.wireEncode()))
        XCTAssertLessThanOrEqual(reassembler.inFlightByteCount, 200)
        XCTAssertEqual(reassembler.inFlightByteCount, 170)

        // Single frame whose totalByteCount exceeds ceiling is rejected.
        let oversized = VideoFrameFragment(
            sequenceNumber: 4,
            fragmentIndex: 0,
            fragmentCount: 2,
            totalByteCount: 250,
            payload: Data(repeating: 0x44, count: 100)
        )
        XCTAssertThrowsError(try reassembler.ingest(oversized.wireEncode()))
    }

    // MARK: - 6. P1: HostInputCommandRouter security defaults & View-Only enforcement

    @MainActor
    func testHostInputCommandRouterDefaultsAndViewOnlyPolicy() async throws {
        let sessionManager = RecordingSessionManager()
        let router = HostInputCommandRouter(
            inputService: RecordingInputInjectionService(),
            webRTCSessionManager: sessionManager,
            eventLogStore: RecordingEventLogStore(),
            modeProvider: HostSessionModeController(mode: .viewOnly)
        )
        router.lockStateProvider = { .lockedOrLoginWindow }
        router.remoteUnlockEnabled = { true }
        defer { router.stopListening() }

        let sessionID = UUID()
        let token = makeTokenHex()
        let terminalOpenReached = expectation(description: "terminalOpen must be rejected when Terminal Mode defaults to false")
        terminalOpenReached.isInverted = true
        router.onTerminalOpen = { _ in terminalOpenReached.fulfill() }

        let profileReached = expectation(description: "virtualDisplayProfile must be rejected in View-Only mode")
        profileReached.isInverted = true
        router.onVirtualDisplayProfileRequest = { _ in profileReached.fulfill() }

        router.startListening(sessionID: sessionID, expectedSessionTokenHex: token)
        sessionManager.emit(try DataChannelEnvelope.controlAuth(
            ControlChannelAuthMessage(sessionID: sessionID, sessionToken: token)
        ))

        // Terminal open must be rejected by default (terminal mode disabled).
        let openMsg = TerminalOpenMessage(
            sessionID: sessionID,
            terminalID: UUID(),
            cols: 80,
            rows: 24,
            startupCommand: nil,
            workspaceID: nil,
            workingDirectory: nil,
            launchExecutable: nil,
            launchArguments: []
        )
        sessionManager.emit(try XCTUnwrap(
            try DataChannelEnvelope.terminalOpen(openMsg).authenticated(using: token, counter: 1)
        ))

        // unlockPassword must be rejected in View-Only mode.
        let unlockMsg = UnlockPasswordMessage(sessionID: sessionID, password: "secret")
        sessionManager.emit(try XCTUnwrap(
            try DataChannelEnvelope.unlockPassword(unlockMsg).authenticated(using: token, counter: 2)
        ))

        // virtualDisplayProfile must be rejected in View-Only mode.
        let profileMsg = VirtualDisplayProfileRequest(sessionID: sessionID, preset: .laptop16x10)
        sessionManager.emit(try XCTUnwrap(
            try DataChannelEnvelope.virtualDisplayProfileRequest(profileMsg).authenticated(using: token, counter: 3)
        ))

        await fulfillment(of: [terminalOpenReached, profileReached], timeout: 0.4)
        XCTAssertGreaterThanOrEqual(router.commandsRejected, 3)
    }

    // MARK: - 7. P1: HostSessionRegistry private permissions (0o700 dir, 0o600 files)

    func testHostSessionRegistryUsesPrivatePermissions() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionRegistryPerms-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let registry = HostSessionRegistry(rootURL: rootURL)
        registry.load()
        let sessionID = UUID()
        registry.upsertSession(sessionID)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: rootURL.path)
        let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirMode, 0o700, "Session registry directory must be 0o700")

        let files = try FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(files.count, 1)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: files[0].path)
        let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(fileMode, 0o600, "Persisted session registry JSON file must be 0o600")
    }

    // MARK: - 8. P1: PersistentTrustedPeerStore ISO-8601 fallback

    func testPersistentTrustedPeerStoreISO8601Fallback() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrustedPeerISO8601-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let peer = TrustedPeer(
            id: UUID(),
            displayName: "ISO Peer",
            fingerprint: makeFingerprint(0xAB),
            trustedAt: Date(timeIntervalSince1970: 1_750_000_000),
            lastSeenAt: Date(timeIntervalSince1970: 1_750_000_500),
            isRevoked: false
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let jsonData = try encoder.encode([peer])
        let fileURL = dir.appendingPathComponent("trusted_peers.json")
        try jsonData.write(to: fileURL)

        let store = PersistentTrustedPeerStore(directory: dir)
        let loadedPeers = try await store.trustedPeers()
        XCTAssertEqual(loadedPeers.count, 1)
        XCTAssertEqual(loadedPeers.first?.id, peer.id)
        XCTAssertEqual(loadedPeers.first?.displayName, "ISO Peer")
        XCTAssertEqual(loadedPeers.first?.fingerprint, peer.fingerprint)

        // Ensure it was NOT moved aside as .corrupt.json.
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(contents.contains(where: { $0.contains(".corrupt") }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    // MARK: - 9. P1: HostTerminalService deinit cleanup

    func testHostTerminalServiceDeinitCleansUpCleanly() {
        weak var weakService: HostTerminalService?
        autoreleasepool {
            let service = HostTerminalService(workspaceService: nil, detachedRetentionSeconds: 60)
            weakService = service
            XCTAssertNotNil(weakService)
        }
        XCTAssertNil(weakService, "HostTerminalService must deallocate cleanly without leaking or crashing")
    }

    // MARK: - 10. SessionReadyMessage remote unlock fields & backward compatibility

    func testSessionReadyMessageRemoteUnlockBackwardCompatibility() throws {
        let sessionID = UUID()
        let caps = NegotiatedCapabilities(videoCodec: .hevc, supportsMultiDisplay: true, supportsAudio: true, supportsMacClient: false)

        // New host carrying explicit sessionMode and supportsRemoteUnlock.
        let full = SessionReadyMessage(
            sessionID: sessionID,
            selectedDisplayID: "1",
            negotiatedCapabilities: caps,
            lockState: .lockedOrLoginWindow,
            sessionMode: .fullControl,
            supportsRemoteUnlock: true
        )
        let fullDecoded = try JSONDecoder().decode(SessionReadyMessage.self, from: JSONEncoder().encode(full))
        XCTAssertEqual(fullDecoded.lockState, .lockedOrLoginWindow)
        XCTAssertEqual(fullDecoded.sessionMode, .fullControl)
        XCTAssertEqual(fullDecoded.supportsRemoteUnlock, true)
        XCTAssertEqual(fullDecoded.allowsRemoteUnlockEntry, true)

        // Disabled setting in fullControl must still advertise false.
        let disabled = SessionReadyMessage(
            sessionID: sessionID,
            negotiatedCapabilities: caps,
            lockState: .lockedOrLoginWindow,
            sessionMode: .fullControl,
            supportsRemoteUnlock: false
        )
        let disabledDecoded = try JSONDecoder().decode(SessionReadyMessage.self, from: JSONEncoder().encode(disabled))
        XCTAssertEqual(disabledDecoded.supportsRemoteUnlock, false)
        XCTAssertEqual(disabledDecoded.allowsRemoteUnlockEntry, false)

        // Legacy payload omitting sessionMode and supportsRemoteUnlock decodes cleanly.
        let legacyJSON = try JSONEncoder().encode(
            SessionReadyMessage(
                sessionID: sessionID,
                selectedDisplayID: "1",
                negotiatedCapabilities: caps,
                lockState: .lockedOrLoginWindow
            )
        )
        let legacyDecoded = try JSONDecoder().decode(SessionReadyMessage.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.sessionMode)
        XCTAssertNil(legacyDecoded.supportsRemoteUnlock)
        XCTAssertNil(legacyDecoded.allowsRemoteUnlockEntry)

        // Mode-only payload falls back cleanly.
        let modeOnly = SessionReadyMessage(
            sessionID: sessionID,
            negotiatedCapabilities: caps,
            sessionMode: .viewOnly
        )
        XCTAssertEqual(modeOnly.allowsRemoteUnlockEntry, false)
    }

    // MARK: - 11. HostInputCommandRouter invokes onControlChannelAuthenticated exactly once

    @MainActor
    func testHostInputCommandRouterFiresControlChannelAuthenticatedOnce() async throws {
        let sessionManager = RecordingSessionManager()
        let router = HostInputCommandRouter(
            inputService: RecordingInputInjectionService(),
            webRTCSessionManager: sessionManager,
            eventLogStore: RecordingEventLogStore(),
            modeProvider: HostSessionModeController(mode: .fullControl)
        )
        defer { router.stopListening() }

        let sessionID = UUID()
        let token = makeTokenHex()
        let wrongToken = String(repeating: "ff", count: 32)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var value = 0
            func increment() { lock.withLock { value += 1 } }
        }
        let counter = Counter()
        let firstAuth = expectation(description: "Valid controlAuth fires callback once")
        router.onControlChannelAuthenticated = {
            counter.increment()
            if counter.value == 1 {
                firstAuth.fulfill()
            }
        }

        router.startListening(sessionID: sessionID, expectedSessionTokenHex: token)

        // Invalid token must NOT fire callback.
        sessionManager.emit(try DataChannelEnvelope.controlAuth(
            ControlChannelAuthMessage(sessionID: sessionID, sessionToken: wrongToken)
        ))
        // First valid token fires callback.
        sessionManager.emit(try DataChannelEnvelope.controlAuth(
            ControlChannelAuthMessage(sessionID: sessionID, sessionToken: token)
        ))
        // Repeated valid token must NOT fire callback again.
        sessionManager.emit(try DataChannelEnvelope.controlAuth(
            ControlChannelAuthMessage(sessionID: sessionID, sessionToken: token)
        ))

        await fulfillment(of: [firstAuth], timeout: 2.0)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(counter.value, 1, "onControlChannelAuthenticated must fire exactly once per session")
    }
}
#endif
