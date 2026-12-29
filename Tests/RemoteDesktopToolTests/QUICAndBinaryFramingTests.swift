#if canImport(Network)
import Foundation
import Network
import XCTest
@testable import SharedModels
@testable import SharedProtocol
@testable import TransportWebRTC

/// Live loopback integration tests for native QUIC transport (`QUICPeerConnectionProvider`),
/// client transport authentication (`0xFE`), fail-closed TLS 1.3 certificate pin verification,
/// automatic TCP fallback when QUIC fails/times out, ordered control-auth stream serialization,
/// and negotiated binary hot-path framing (`0x04` audio, `0x05` input, `0x06` file chunk).
@available(macOS 13.0, iOS 16.0, *)
final class QUICAndBinaryFramingTests: XCTestCase {

    private func makeSessionTokenHex(seed: Int = 13) -> String {
        let bytes = (0..<32).map { UInt8(($0 * 7 + seed) & 0xFF) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func waitForCondition(
        timeout: TimeInterval = 5.0,
        pollIntervalNs: UInt64 = 25_000_000,
        _ condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        return condition()
    }

    /// Runs `operation` with a real cancellation-propagating timeout so a missed message
    /// fails promptly instead of deadlocking `withTaskGroup`.
    private func awaitWithTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: - 1. Live Loopback QUIC Handshake + Control + Video Frame

    func testLiveLoopbackQUICReachesReadyAndTransfersControlAndVideo() async throws {
        let tokenHex = makeSessionTokenHex()
        let sessionID = UUID()

        let hostProvider = QUICPeerConnectionProvider()
        hostProvider.preferQUIC = true
        hostProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let clientProvider = QUICPeerConnectionProvider()
        clientProvider.preferQUIC = true
        clientProvider.setRemoteHost("127.0.0.1")
        clientProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        // Default production configuration uses reliable ordered independent QUIC streams.
        XCTAssertFalse(hostProvider.enableDatagrams)
        XCTAssertFalse(clientProvider.enableDatagrams)

        let hostManager = WebRTCSessionManager(peerConnectionProvider: hostProvider)
        let clientManager = WebRTCSessionManager(peerConnectionProvider: clientProvider)
        hostManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
        clientManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
        hostManager.usesControlChannelAuthV2 = true
        clientManager.usesControlChannelAuthV2 = true

        defer {
            Task {
                await clientManager.closeSession()
                await hostManager.closeSession()
            }
        }

        try await hostManager.prepareSession(id: sessionID, role: .host)
        try await clientManager.prepareSession(id: sessionID, role: .client)

        let offer = try await clientManager.createOffer(
            sessionID: sessionID,
            qualityPreset: .balanced,
            displayID: nil
        )
        let answer = try await hostManager.applyRemoteOffer(offer)

        // Verify the answer carries QUIC port, TCP fallback dataPort, and cert pin.
        let desc = try XCTUnwrap(QUICSessionDescriptor.decoded(from: answer.sdp))
        XCTAssertTrue(desc.isQUICCapable)
        XCTAssertNotNil(desc.quicPort)
        XCTAssertNotNil(desc.dataPort, "QUIC answer must also advertise TCP dataPort for fallback")
        XCTAssertEqual(desc.serverCertificateSHA256?.count, 64)

        let hostControlStream = hostManager.receiveDataMessages()
        let clientVideoStream = clientManager.receivedVideoFrames()

        try await clientManager.applyRemoteAnswer(answer)

        let connected = await waitForCondition(timeout: 5.0) {
            hostManager.connectionState == .connected
                && clientManager.connectionState == .connected
                && hostManager.dataChannelState == .open
                && clientManager.dataChannelState == .open
        }
        XCTAssertTrue(
            connected,
            "QUIC loopback did not reach ready/open: host=(\(hostManager.connectionState), \(hostManager.dataChannelState)), client=(\(clientManager.connectionState), \(clientManager.dataChannelState))"
        )

        // Send an authenticated input command from client -> host over QUIC.
        let inputCmd = InputCommandMessage(
            sessionID: sessionID,
            command: .key(KeyCommand(keyCode: 42, action: .down))
        )
        try await clientManager.sendInputCommand(inputCmd)

        let receivedEnv = await awaitWithTimeout(seconds: 3.0) {
            for await env in hostControlStream {
                if env.kind == .inputCommand { return env }
            }
            return nil
        }
        let controlEnv = try XCTUnwrap(receivedEnv, "Host did not receive inputCommand over QUIC")
        let decodedCmd = try controlEnv.decodeInputCommand()
        XCTAssertEqual(decodedCmd.sessionID, sessionID)
        XCTAssertEqual(decodedCmd.command, inputCmd.command)

        // Send a video keyframe from host -> client over QUIC.
        let testFrame = VideoFrameData(
            codec: .h264,
            data: Data(repeating: 0x5A, count: 2048),
            isKeyframe: true,
            presentationTimestamp: 1.5,
            width: 1280,
            height: 720,
            sequenceNumber: 1,
            parameterSets: Data([0x00, 0x00, 0x00, 0x01, 0x67]),
            displayID: 0
        )
        try hostManager.sendVideoFrame(testFrame)

        let receivedVideo = await awaitWithTimeout(seconds: 3.0) {
            for await frame in clientVideoStream {
                return frame
            }
            return nil
        }
        let video = try XCTUnwrap(receivedVideo, "Client did not receive video frame over QUIC")
        XCTAssertEqual(video.sequenceNumber, 1)
        XCTAssertEqual(video.width, 1280)
        XCTAssertEqual(video.height, 720)
        XCTAssertEqual(video.data, testFrame.data)
    }

    // MARK: - 2. Automatic TCP Fallback When QUIC Times Out / UDP Blocked

    func testQUICTimeoutFallsBackAutomaticallyToAdvertisedTCPDataPort() async throws {
        let tokenHex = makeSessionTokenHex()
        let sessionID = UUID()

        let hostProvider = QUICPeerConnectionProvider()
        hostProvider.preferQUIC = true
        hostProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let clientProvider = QUICPeerConnectionProvider()
        clientProvider.preferQUIC = true
        clientProvider.quicConnectTimeout = 0.5
        clientProvider.setRemoteHost("127.0.0.1")
        clientProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let hostManager = WebRTCSessionManager(peerConnectionProvider: hostProvider)
        let clientManager = WebRTCSessionManager(peerConnectionProvider: clientProvider)
        hostManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
        clientManager.configureControlChannelAuth(sessionTokenHex: tokenHex)

        defer {
            Task {
                await clientManager.closeSession()
                await hostManager.closeSession()
            }
        }

        try await hostManager.prepareSession(id: sessionID, role: .host)
        try await clientManager.prepareSession(id: sessionID, role: .client)

        let offer = try await clientManager.createOffer(
            sessionID: sessionID,
            qualityPreset: .balanced,
            displayID: nil
        )
        var answer = try await hostManager.applyRemoteOffer(offer)

        // Point the QUIC UDP port at an unreachable/unused port (simulating UDP blocked),
        // while keeping the host's real TCP fallback `dataPort` intact.
        var desc = try XCTUnwrap(QUICSessionDescriptor.decoded(from: answer.sdp))
        XCTAssertNotNil(desc.dataPort)
        desc.quicPort = 1
        answer = SessionAnswerMessage(
            sessionID: answer.sessionID,
            sdp: desc.encoded(),
            acceptedDisplayID: answer.acceptedDisplayID
        )

        let hostControlStream = hostManager.receiveDataMessages()
        let clientVideoStream = clientManager.receivedVideoFrames()
        try await clientManager.applyRemoteAnswer(answer)

        let connectedViaFallback = await waitForCondition(timeout: 5.0) {
            hostManager.connectionState == .connected
                && clientManager.connectionState == .connected
                && hostManager.dataChannelState == .open
                && clientManager.dataChannelState == .open
        }
        XCTAssertTrue(
            connectedViaFallback,
            "Client did not fall back to TCP dataPort: host=\(hostManager.connectionState), client=\(clientManager.connectionState)"
        )

        // Verify control channel works on TCP fallback (tags not swapped).
        let ping = PingMessage()
        try clientManager.sendDataMessage(try DataChannelEnvelope.ping(ping))

        let receivedPing = await awaitWithTimeout(seconds: 3.0) {
            for await env in hostControlStream {
                if env.kind == .ping, let p = try? env.decodePing() {
                    return p
                }
            }
            return nil
        }
        XCTAssertEqual(receivedPing?.id, ping.id)

        // Verify video channel also works on TCP fallback (both channel tags match).
        let frame = VideoFrameData(
            codec: .h264,
            data: Data(repeating: 0x2B, count: 1024),
            isKeyframe: true,
            presentationTimestamp: 0.5,
            width: 640,
            height: 360,
            sequenceNumber: 7,
            parameterSets: Data([0x00, 0x00, 0x00, 0x01, 0x67]),
            displayID: 0
        )
        try hostManager.sendVideoFrame(frame)
        let receivedVideo = await awaitWithTimeout(seconds: 3.0) {
            for await v in clientVideoStream {
                return v
            }
            return nil
        }
        XCTAssertEqual(receivedVideo?.sequenceNumber, 7)
        XCTAssertEqual(receivedVideo?.data, frame.data)
    }

    // MARK: - 3. Certificate Pin Mismatch Fails Closed (Even With TCP dataPort Present)

    func testQUICRejectsWrongServerCertificatePinEvenWhenTCPFallbackPortPresent() async throws {
        let tokenHex = makeSessionTokenHex()
        let sessionID = UUID()

        let hostProvider = QUICPeerConnectionProvider()
        hostProvider.preferQUIC = true
        hostProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let clientProvider = QUICPeerConnectionProvider()
        clientProvider.preferQUIC = true
        clientProvider.quicConnectTimeout = 1.5
        clientProvider.setRemoteHost("127.0.0.1")
        clientProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let hostManager = WebRTCSessionManager(peerConnectionProvider: hostProvider)
        let clientManager = WebRTCSessionManager(peerConnectionProvider: clientProvider)
        hostManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
        clientManager.configureControlChannelAuth(sessionTokenHex: tokenHex)

        defer {
            Task {
                await clientManager.closeSession()
                await hostManager.closeSession()
            }
        }

        try await hostManager.prepareSession(id: sessionID, role: .host)
        try await clientManager.prepareSession(id: sessionID, role: .client)

        let offer = try await clientManager.createOffer(
            sessionID: sessionID,
            qualityPreset: .balanced,
            displayID: nil
        )
        var answer = try await hostManager.applyRemoteOffer(offer)

        // Tamper the certificate pin while deliberately keeping `dataPort` non-nil:
        // a certificate pin mismatch MUST fail closed and NEVER downgrade to TCP.
        var desc = try XCTUnwrap(QUICSessionDescriptor.decoded(from: answer.sdp))
        XCTAssertNotNil(desc.dataPort)
        desc.serverCertificateSHA256 = String(repeating: "0", count: 64)
        answer = SessionAnswerMessage(
            sessionID: answer.sessionID,
            sdp: desc.encoded(),
            acceptedDisplayID: answer.acceptedDisplayID
        )

        try await clientManager.applyRemoteAnswer(answer)

        let failed = await waitForCondition(timeout: 4.0) {
            clientManager.connectionState == .failed
        }
        XCTAssertTrue(failed, "Client must fail closed when QUIC server certificate pin mismatches, even when TCP dataPort is advertised")
        XCTAssertNotEqual(clientManager.dataChannelState, .open)
        XCTAssertNotEqual(hostManager.connectionState, .connected)
    }

    // MARK: - 4. Unauthenticated QUIC Peer Cannot Promote or Hijack Host Session

    func testUnauthenticatedQUICPeerCannotPromoteOrHijackHostSession() async throws {
        let hostTokenHex = makeSessionTokenHex(seed: 13)
        let wrongTokenHex = makeSessionTokenHex(seed: 99)
        let sessionID = UUID()

        let hostProvider = QUICPeerConnectionProvider()
        hostProvider.preferQUIC = true
        hostProvider.configureTransportSecurity(sessionTokenHex: hostTokenHex)

        let attackerProvider = QUICPeerConnectionProvider()
        attackerProvider.preferQUIC = true
        attackerProvider.quicConnectTimeout = 1.0
        attackerProvider.setRemoteHost("127.0.0.1")
        attackerProvider.configureTransportSecurity(sessionTokenHex: wrongTokenHex)

        let legitimateProvider = QUICPeerConnectionProvider()
        legitimateProvider.preferQUIC = true
        legitimateProvider.setRemoteHost("127.0.0.1")
        legitimateProvider.configureTransportSecurity(sessionTokenHex: hostTokenHex)

        let hostManager = WebRTCSessionManager(peerConnectionProvider: hostProvider)
        let attackerManager = WebRTCSessionManager(peerConnectionProvider: attackerProvider)
        let legitimateManager = WebRTCSessionManager(peerConnectionProvider: legitimateProvider)
        hostManager.configureControlChannelAuth(sessionTokenHex: hostTokenHex)
        attackerManager.configureControlChannelAuth(sessionTokenHex: wrongTokenHex)
        legitimateManager.configureControlChannelAuth(sessionTokenHex: hostTokenHex)

        defer {
            Task {
                await attackerManager.closeSession()
                await legitimateManager.closeSession()
                await hostManager.closeSession()
            }
        }

        try await hostManager.prepareSession(id: sessionID, role: .host)
        try await attackerManager.prepareSession(id: sessionID, role: .client)
        try await legitimateManager.prepareSession(id: sessionID, role: .client)

        let offer = try await legitimateManager.createOffer(
            sessionID: sessionID,
            qualityPreset: .balanced,
            displayID: nil
        )
        let answer = try await hostManager.applyRemoteOffer(offer)

        // Strip dataPort on attacker's copy so attacker only targets the QUIC UDP port.
        var attackerDesc = try XCTUnwrap(QUICSessionDescriptor.decoded(from: answer.sdp))
        attackerDesc.dataPort = nil
        let attackerAnswer = SessionAnswerMessage(
            sessionID: answer.sessionID,
            sdp: attackerDesc.encoded(),
            acceptedDisplayID: answer.acceptedDisplayID
        )

        // 1) Attacker with wrong session token connects to QUIC port BEFORE legitimate client.
        try await attackerManager.applyRemoteAnswer(attackerAnswer)
        let attackerFailed = await waitForCondition(timeout: 3.0) {
            attackerManager.connectionState == .failed
        }
        XCTAssertTrue(attackerFailed, "Unauthenticated QUIC peer must be rejected by host")
        XCTAssertNotEqual(hostManager.connectionState, .connected, "Host must not promote unauthenticated QUIC peer")
        XCTAssertNotEqual(hostManager.dataChannelState, .open, "Host must not open channels for unauthenticated QUIC peer")

        // 2) Legitimate client with the real session token still connects cleanly.
        let hostControlStream = hostManager.receiveDataMessages()
        try await legitimateManager.applyRemoteAnswer(answer)
        let legitConnected = await waitForCondition(timeout: 5.0) {
            hostManager.connectionState == .connected
                && legitimateManager.connectionState == .connected
                && hostManager.dataChannelState == .open
                && legitimateManager.dataChannelState == .open
        }
        XCTAssertTrue(legitConnected, "Legitimate client should still connect after rejected attacker")

        // 3) Second unauthenticated attempt AFTER legitimate connection must NOT hijack or drop it.
        let secondAttackerProvider = QUICPeerConnectionProvider()
        secondAttackerProvider.preferQUIC = true
        secondAttackerProvider.quicConnectTimeout = 0.5
        secondAttackerProvider.setRemoteHost("127.0.0.1")
        secondAttackerProvider.configureTransportSecurity(sessionTokenHex: wrongTokenHex)
        let secondAttacker = WebRTCSessionManager(peerConnectionProvider: secondAttackerProvider)
        secondAttacker.configureControlChannelAuth(sessionTokenHex: wrongTokenHex)
        defer { Task { await secondAttacker.closeSession() } }
        try await secondAttacker.prepareSession(id: sessionID, role: .client)
        try await secondAttacker.applyRemoteAnswer(attackerAnswer)

        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(hostManager.connectionState, .connected)
        XCTAssertEqual(legitimateManager.connectionState, .connected)

        let ping = PingMessage()
        try legitimateManager.sendDataMessage(try DataChannelEnvelope.ping(ping))
        let receivedPing = await awaitWithTimeout(seconds: 3.0) {
            for await env in hostControlStream {
                if env.kind == .ping, let p = try? env.decodePing() {
                    return p
                }
            }
            return nil
        }
        XCTAssertEqual(receivedPing?.id, ping.id, "Active legitimate session must remain intact after hijack attempt")
    }

    // MARK: - 5. Interleaved Control (0x00) + Binary Input (0x05) + File Chunk (0x06) Ordering Over QUIC

    func testInterleavedControlInputAndFileChunksOverQUICPreserveMonotonicAuthOrder() async throws {
        let tokenHex = makeSessionTokenHex()
        let sessionID = UUID()

        let hostProvider = QUICPeerConnectionProvider()
        hostProvider.preferQUIC = true
        hostProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let clientProvider = QUICPeerConnectionProvider()
        clientProvider.preferQUIC = true
        clientProvider.setRemoteHost("127.0.0.1")
        clientProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let hostManager = WebRTCSessionManager(peerConnectionProvider: hostProvider)
        let clientManager = WebRTCSessionManager(peerConnectionProvider: clientProvider)
        hostManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
        clientManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
        hostManager.usesControlChannelAuthV2 = true
        clientManager.usesControlChannelAuthV2 = true
        hostManager.usesBinaryHotPathFraming = true
        clientManager.usesBinaryHotPathFraming = true

        defer {
            Task {
                await clientManager.closeSession()
                await hostManager.closeSession()
            }
        }

        try await hostManager.prepareSession(id: sessionID, role: .host)
        try await clientManager.prepareSession(id: sessionID, role: .client)

        let offer = try await clientManager.createOffer(sessionID: sessionID, qualityPreset: .balanced, displayID: nil)
        let answer = try await hostManager.applyRemoteOffer(offer)

        let hostMessages = hostManager.receiveDataMessages()
        try await clientManager.applyRemoteAnswer(answer)

        let ready = await waitForCondition(timeout: 5.0) {
            hostManager.connectionState == .connected
                && clientManager.connectionState == .connected
                && hostManager.dataChannelState == .open
                && clientManager.dataChannelState == .open
        }
        XCTAssertTrue(ready)

        // Rapidly interleave 30 authenticated envelopes across all three control-auth tags:
        // tag 0x00 (requestKeyframe), tag 0x05 (binary inputCommand), tag 0x06 (binary fileChunk).
        let transferID = UUID()
        let senderID = UUID()
        let rounds = 10
        let expectedTotal = rounds * 3

        for i in 0..<rounds {
            try clientManager.sendDataMessage(try DataChannelEnvelope.requestKeyframe(sessionID: sessionID))

            let input = InputCommandMessage(
                sessionID: sessionID,
                command: .pointerMove(PointerMoveCommand(location: DesktopPoint(x: Double(i * 10), y: Double(i * 5)), displayID: "1"))
            )
            try await clientManager.sendInputCommand(input)

            let rawChunkData = Data("chunk-\(i)".utf8)
            let chunk = FileTransferChunkMessage(
                transferID: transferID,
                sessionID: sessionID,
                senderDeviceID: senderID,
                fileName: "interleaved.bin",
                sanitizedFileName: "interleaved.bin",
                fileSize: Int64(rawChunkData.count * rounds),
                checksum: String(repeating: "a", count: 64),
                createdAt: Date(),
                chunkIndex: i,
                totalChunks: rounds,
                byteOffset: Int64(i * rawChunkData.count),
                chunkChecksum: String(repeating: "b", count: 64),
                data: rawChunkData
            )
            try clientManager.sendDataMessage(try DataChannelEnvelope.fileTransfer(.chunk(chunk), sessionID: sessionID))
        }

        let collected = await awaitWithTimeout(seconds: 5.0) { () -> [DataChannelEnvelope]? in
            var items: [DataChannelEnvelope] = []
            for await env in hostMessages {
                if env.kind == .requestKeyframe || env.kind == .inputCommand || env.kind == .fileTransfer {
                    items.append(env)
                    if items.count == expectedTotal { return items }
                }
            }
            return items
        } ?? []

        XCTAssertEqual(collected.count, expectedTotal, "Expected all \(expectedTotal) interleaved authenticated envelopes over QUIC")
        XCTAssertEqual(
            hostManager.inboundControlAuthRejectionCount,
            0,
            "Interleaved control/input/fileChunk frames over QUIC must not reorder and trigger replay rejections"
        )
    }

    // MARK: - 6. Binary Hot-Path Framing (Audio / Input / FileChunk) + JSON Fallback

    func testBinaryHotPathFramingRoundTripOverLiveTransportAndJSONFallback() async throws {
        let tokenHex = makeSessionTokenHex()
        let sessionID = UUID()

        let hostProvider = LANPeerConnectionProvider()
        hostProvider.configureTransportSecurity(sessionTokenHex: tokenHex)
        let clientProvider = LANPeerConnectionProvider()
        clientProvider.setRemoteHost("127.0.0.1")
        clientProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let hostManager = WebRTCSessionManager(peerConnectionProvider: hostProvider)
        let clientManager = WebRTCSessionManager(peerConnectionProvider: clientProvider)
        hostManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
        clientManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
        hostManager.usesControlChannelAuthV2 = true
        clientManager.usesControlChannelAuthV2 = true
        hostManager.usesBinaryHotPathFraming = true
        clientManager.usesBinaryHotPathFraming = true

        defer {
            Task {
                await clientManager.closeSession()
                await hostManager.closeSession()
            }
        }

        try await hostManager.prepareSession(id: sessionID, role: .host)
        try await clientManager.prepareSession(id: sessionID, role: .client)

        let offer = try await clientManager.createOffer(sessionID: sessionID, qualityPreset: .balanced, displayID: nil)
        let answer = try await hostManager.applyRemoteOffer(offer)

        let hostMessages = hostManager.receiveDataMessages()
        let clientMessages = clientManager.receiveDataMessages()
        try await clientManager.applyRemoteAnswer(answer)

        let ready = await waitForCondition(timeout: 5.0) {
            hostManager.connectionState == .connected
                && clientManager.connectionState == .connected
                && hostManager.dataChannelState == .open
                && clientManager.dataChannelState == .open
        }
        XCTAssertTrue(ready)

        // 1) Host -> Client: Audio frame via binary hot-path tag 0x04
        let audio = AudioFrameMessage(
            frameID: 11,
            sampleTime: 0.25,
            audioData: Data(repeating: 0x33, count: 160),
            sampleRate: 48_000,
            channelCount: 2,
            codec: "opus"
        )
        try hostManager.sendDataMessage(try DataChannelEnvelope.audioFrame(audio, sessionID: sessionID))

        let receivedAudio = await awaitWithTimeout(seconds: 2.0) {
            for await env in clientMessages {
                if env.kind == .audioFrame, let msg = try? env.decodeAudioFrame() {
                    return msg
                }
            }
            return nil
        }
        XCTAssertEqual(receivedAudio?.frameID, audio.frameID)
        XCTAssertEqual(receivedAudio?.audioData, audio.audioData)

        // 2) Client -> Host: Input command (0x05) + File chunk (0x06) via binary hot-path
        let input = InputCommandMessage(
            sessionID: sessionID,
            command: .pointerMove(PointerMoveCommand(location: DesktopPoint(x: 320, y: 240), displayID: "1"))
        )
        let rawChunkData = Data("hello-binary-chunk".utf8)
        let chunk = FileTransferChunkMessage(
            transferID: UUID(),
            sessionID: sessionID,
            senderDeviceID: UUID(),
            fileName: "chunk.bin",
            sanitizedFileName: "chunk.bin",
            fileSize: Int64(rawChunkData.count),
            checksum: String(repeating: "c", count: 64),
            createdAt: Date(),
            chunkIndex: 0,
            totalChunks: 1,
            byteOffset: 0,
            chunkChecksum: String(repeating: "d", count: 64),
            data: rawChunkData
        )

        try await clientManager.sendInputCommand(input)
        try clientManager.sendDataMessage(try DataChannelEnvelope.fileTransfer(.chunk(chunk), sessionID: sessionID))

        let collected = await awaitWithTimeout(seconds: 3.0) { () -> [DataChannelEnvelope]? in
            var items: [DataChannelEnvelope] = []
            for await env in hostMessages {
                if env.kind == .inputCommand || env.kind == .fileTransfer {
                    items.append(env)
                    if items.count == 2 { return items }
                }
            }
            return items
        } ?? []

        XCTAssertEqual(collected.count, 2, "Expected both binary input and binary file chunk on host")
        let decodedInput = try collected.first(where: { $0.kind == .inputCommand })?.decodeInputCommand()
        XCTAssertEqual(decodedInput?.command, input.command)
        if case .chunk(let decodedChunk) = try collected.first(where: { $0.kind == .fileTransfer })?.decodeFileTransfer() {
            XCTAssertEqual(decodedChunk.transferID, chunk.transferID)
            XCTAssertEqual(decodedChunk.data, chunk.data)
        } else {
            XCTFail("Expected decoded FileTransferChunkMessage over binary hot-path")
        }

        // 3) JSON fallback: disable binary framing on client and confirm host still accepts JSON input
        clientManager.usesBinaryHotPathFraming = false
        let fallbackInput = InputCommandMessage(
            sessionID: sessionID,
            command: .key(KeyCommand(keyCode: 12, action: .up))
        )
        let fallbackMessages = hostManager.receiveDataMessages()
        try await clientManager.sendInputCommand(fallbackInput)
        let receivedFallback = await awaitWithTimeout(seconds: 2.0) {
            for await env in fallbackMessages {
                if env.kind == .inputCommand, let msg = try? env.decodeInputCommand() {
                    return msg
                }
            }
            return nil
        }
        XCTAssertEqual(receivedFallback?.command, fallbackInput.command)
    }

    // MARK: - 6. Early Host -> Client Control Frame Buffering (Remote Unlock Regression)

    func testHostImmediateHostStatusUponConnectIsNotDroppedBeforeClientDelegateAttached() async throws {
        for iteration in 1...5 {
            let tokenHex = makeSessionTokenHex(seed: 40 + iteration)
            let sessionID = UUID()
            let hostID = UUID()
            let display = DisplayDescriptor(
                id: "1",
                name: "Built-in Display",
                frame: DesktopRect(origin: DesktopPoint(x: 0, y: 0), size: DesktopSize(width: 1440, height: 900)),
                pixelSize: DesktopSize(width: 2880, height: 1800),
                scaleFactor: 2.0,
                isPrimary: true
            )
            let layout = DisplayLayout(displays: [display], primaryDisplayID: display.id, virtualBounds: display.frame)
            let config = DisplayStreamConfiguration(display: display, streamWidth: 2880, streamHeight: 1800)

            let hostProvider = QUICPeerConnectionProvider()
            hostProvider.preferQUIC = true
            hostProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

            let clientProvider = QUICPeerConnectionProvider()
            clientProvider.preferQUIC = true
            clientProvider.setRemoteHost("127.0.0.1")
            clientProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

            let hostManager = WebRTCSessionManager(peerConnectionProvider: hostProvider)
            let clientManager = WebRTCSessionManager(peerConnectionProvider: clientProvider)
            hostManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
            clientManager.configureControlChannelAuth(sessionTokenHex: tokenHex)
            hostManager.usesControlChannelAuthV2 = true
            clientManager.usesControlChannelAuthV2 = true

            defer {
                Task {
                    await clientManager.closeSession()
                    await hostManager.closeSession()
                }
            }

            try await hostManager.prepareSession(id: sessionID, role: .host)
            try await clientManager.prepareSession(id: sessionID, role: .client)

            let offer = try await clientManager.createOffer(
                sessionID: sessionID,
                qualityPreset: .balanced,
                displayID: nil
            )
            let answer = try await hostManager.applyRemoteOffer(offer)

            let clientMessages = clientManager.receiveDataMessages()
            let hostConnUpdates = hostManager.connectionStateUpdates()

            // Mirror HostSessionCoordinator: push displayLayout, displayConfigurationChanged,
            // and hostStatus IMMEDIATELY when host reaches .connected — before client finishes
            // processing its auth ack and attaching channel delegates.
            let hostSendTask = Task {
                for await state in hostConnUpdates {
                    if state == .connected {
                        if let e1 = try? DataChannelEnvelope.displayLayout(DisplayLayoutMessage(layout: layout)) {
                            try? hostManager.sendDataMessage(e1)
                        }
                        if let e2 = try? DataChannelEnvelope.displayConfigurationChanged(
                            DisplayConfigurationChangedMessage(sessionID: sessionID, configuration: config, layout: layout, reason: "initial")
                        ) {
                            try? hostManager.sendDataMessage(e2)
                        }
                        if let e3 = try? DataChannelEnvelope.hostStatus(
                            HostStatusMessage(
                                hostID: hostID,
                                connectionState: .connected,
                                activeSessionID: sessionID,
                                displayLayout: layout,
                                selectedDisplayID: display.id,
                                sessionMode: .fullControl,
                                lockState: .lockedOrLoginWindow,
                                supportsRemoteUnlock: true
                            )
                        ) {
                            try? hostManager.sendDataMessage(e3)
                        }
                        break
                    }
                }
            }

            try await clientManager.applyRemoteAnswer(answer)

            let collected = await awaitWithTimeout(seconds: 4.0) { () -> [DataChannelEnvelope]? in
                var received: [DataChannelEnvelope] = []
                for await env in clientMessages {
                    received.append(env)
                    if received.count == 3 { return received }
                }
                return received
            } ?? []
            hostSendTask.cancel()

            XCTAssertEqual(
                collected.map(\.kind),
                [.displayLayout, .displayConfigurationChanged, .hostStatus],
                "Iteration \(iteration): client dropped or reordered early control messages over QUIC"
            )
            if let statusEnv = collected.last, let status = try? statusEnv.decodeHostStatus() {
                XCTAssertEqual(status.activeSessionID, sessionID, "Iteration \(iteration)")
                XCTAssertEqual(status.lockState, .lockedOrLoginWindow, "Iteration \(iteration)")
                XCTAssertEqual(status.supportsRemoteUnlock, true, "Iteration \(iteration)")
                XCTAssertEqual(status.allowsRemoteUnlockEntry, true, "Iteration \(iteration)")
            } else {
                XCTFail("Iteration \(iteration): missing decoded HostStatusMessage")
            }

            await clientManager.closeSession()
            await hostManager.closeSession()
        }
    }

    func testQUICAndLANDataChannelBufferEarlyInboundFramesInFIFOOrder() {
        final class ReentrantRecordingDelegate: DataChannelDelegate, @unchecked Sendable {
            private let lock = NSLock()
            var received: [String] = []
            private let onFirst: (any DataChannelProtocol) -> Void

            init(onFirst: @escaping (any DataChannelProtocol) -> Void) {
                self.onFirst = onFirst
            }

            func dataChannel(_ channel: any DataChannelProtocol, didChangeState state: DataChannelState) {}

            func dataChannel(_ channel: any DataChannelProtocol, didReceiveData data: Data) {
                let text = String(decoding: data, as: UTF8.self)
                let isFirst: Bool = lock.withLock {
                    received.append(text)
                    return received.count == 1
                }
                if isFirst {
                    onFirst(channel)
                }
            }
        }

        // QUICDataChannel FIFO + reentrant receive during drain
        let dummyQUICConn = QUICPeerConnection(
            remoteHost: nil,
            fixedQUICPort: nil,
            sessionTokenHex: nil,
            enableDatagrams: false,
            allowZeroRTT: false,
            localIdentity: nil,
            fallbackProvider: LANPeerConnectionProvider(),
            fallbackConfiguration: WebRTCConfiguration(),
            delegate: DummyPeerConnectionDelegate()
        )
        let quicChannel = QUICDataChannel(label: "control", channelTag: 0, preferDatagram: false, connection: dummyQUICConn)
        quicChannel.receiveData(Data("first".utf8))
        quicChannel.receiveData(Data("second".utf8))
        let quicDelegate = ReentrantRecordingDelegate { ch in
            (ch as? QUICDataChannel)?.receiveData(Data("third".utf8))
        }
        quicChannel.setDelegate(quicDelegate)
        XCTAssertEqual(quicDelegate.received, ["first", "second", "third"])

        // LANDataChannel FIFO + reentrant receive during drain
        let dummyLANConn = LANPeerConnection(
            remoteHost: nil,
            delegate: DummyPeerConnectionDelegate()
        )
        let lanChannel = LANDataChannel(label: "control", channelTag: 0, connection: dummyLANConn)
        lanChannel.receiveData(Data("first".utf8))
        lanChannel.receiveData(Data("second".utf8))
        let lanDelegate = ReentrantRecordingDelegate { ch in
            (ch as? LANDataChannel)?.receiveData(Data("third".utf8))
        }
        lanChannel.setDelegate(lanDelegate)
        XCTAssertEqual(lanDelegate.received, ["first", "second", "third"])
    }

    private final class DummyPeerConnectionDelegate: PeerConnectionDelegate, @unchecked Sendable {
        func peerConnection(_ pc: any PeerConnectionProtocol, didChangeConnectionState state: PeerConnectionState) {}
        func peerConnection(_ pc: any PeerConnectionProtocol, didChangeICEConnectionState state: ICEConnectionState) {}
        func peerConnection(_ pc: any PeerConnectionProtocol, didChangeICEGatheringState state: ICEGatheringState) {}
        func peerConnection(_ pc: any PeerConnectionProtocol, didGenerateICECandidate candidate: ICECandidate) {}
        func peerConnection(_ pc: any PeerConnectionProtocol, didOpenDataChannel channel: any DataChannelProtocol) {}
    }
}
#endif
