#if canImport(Network)
import Foundation
import Network
import XCTest
@testable import SharedModels
@testable import SharedProtocol
@testable import TransportWebRTC

/// Live loopback integration tests for native QUIC transport (`QUICPeerConnectionProvider`),
/// automatic TCP fallback when QUIC fails/times out, TLS 1.3 certificate pin verification,
/// and negotiated binary hot-path framing (`0x04` audio, `0x05` input, `0x06` file chunk).
@available(macOS 13.0, iOS 16.0, *)
final class QUICAndBinaryFramingTests: XCTestCase {

    private func makeSessionTokenHex() -> String {
        let bytes = (0..<32).map { UInt8(($0 * 7 + 13) & 0xFF) }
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

    // MARK: - 1. Live Loopback QUIC Handshake + Control + Video Frame

    func testLiveLoopbackQUICReachesReadyAndTransfersControlAndVideo() async throws {
        let tokenHex = makeSessionTokenHex()
        let sessionID = UUID()

        let hostProvider = QUICPeerConnectionProvider()
        hostProvider.preferQUIC = true
        hostProvider.enableDatagrams = false
        hostProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let clientProvider = QUICPeerConnectionProvider()
        clientProvider.preferQUIC = true
        clientProvider.enableDatagrams = false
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
        let receivedControlTask = Task<DataChannelEnvelope?, Never> {
            for await env in hostControlStream {
                if env.kind == .inputCommand { return env }
            }
            return nil
        }
        try await clientManager.sendInputCommand(inputCmd)

        let receivedEnv = await withTaskGroup(of: DataChannelEnvelope?.self) { group in
            group.addTask { await receivedControlTask.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        receivedControlTask.cancel()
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
        let receivedVideoTask = Task<VideoFrameData?, Never> {
            for await frame in clientVideoStream {
                return frame
            }
            return nil
        }
        try hostManager.sendVideoFrame(testFrame)

        let receivedVideo = await withTaskGroup(of: VideoFrameData?.self) { group in
            group.addTask { await receivedVideoTask.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        receivedVideoTask.cancel()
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
        hostProvider.enableDatagrams = false
        hostProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let clientProvider = QUICPeerConnectionProvider()
        clientProvider.preferQUIC = true
        clientProvider.enableDatagrams = false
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

        let ping = PingMessage()
        let pingTask = Task<PingMessage?, Never> {
            for await env in hostControlStream {
                if env.kind == .ping, let p = try? env.decodePing() {
                    return p
                }
            }
            return nil
        }
        try clientManager.sendDataMessage(try DataChannelEnvelope.ping(ping))

        let receivedPing = await withTaskGroup(of: PingMessage?.self) { group in
            group.addTask { await pingTask.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        pingTask.cancel()
        XCTAssertEqual(receivedPing?.id, ping.id)
    }

    // MARK: - 3. Certificate Pin Mismatch Fails Closed

    func testQUICRejectsWrongServerCertificatePinWhenNoTCPFallback() async throws {
        let tokenHex = makeSessionTokenHex()
        let sessionID = UUID()

        let hostProvider = QUICPeerConnectionProvider()
        hostProvider.preferQUIC = true
        hostProvider.enableDatagrams = false
        hostProvider.configureTransportSecurity(sessionTokenHex: tokenHex)

        let clientProvider = QUICPeerConnectionProvider()
        clientProvider.preferQUIC = true
        clientProvider.enableDatagrams = false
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

        var desc = try XCTUnwrap(QUICSessionDescriptor.decoded(from: answer.sdp))
        desc.serverCertificateSHA256 = String(repeating: "0", count: 64)
        desc.dataPort = nil
        answer = SessionAnswerMessage(
            sessionID: answer.sessionID,
            sdp: desc.encoded(),
            acceptedDisplayID: answer.acceptedDisplayID
        )

        try await clientManager.applyRemoteAnswer(answer)

        let failed = await waitForCondition(timeout: 4.0) {
            clientManager.connectionState == .failed
        }
        XCTAssertTrue(failed, "Client must fail closed when QUIC server certificate pin mismatches")
        XCTAssertNotEqual(clientManager.dataChannelState, .open)
    }

    // MARK: - 4. Binary Hot-Path Framing (Audio / Input / FileChunk) + JSON Fallback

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
        let receivedAudioTask = Task<AudioFrameMessage?, Never> {
            for await env in clientMessages {
                if env.kind == .audioFrame, let msg = try? env.decodeAudioFrame() {
                    return msg
                }
            }
            return nil
        }
        try hostManager.sendDataMessage(try DataChannelEnvelope.audioFrame(audio, sessionID: sessionID))

        let receivedAudio = await withTaskGroup(of: AudioFrameMessage?.self) { group in
            group.addTask { await receivedAudioTask.value }
            group.addTask { try? await Task.sleep(nanoseconds: 2_000_000_000); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        receivedAudioTask.cancel()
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

        let hostCollectTask = Task<[DataChannelEnvelope], Never> {
            var collected: [DataChannelEnvelope] = []
            for await env in hostMessages {
                if env.kind == .inputCommand || env.kind == .fileTransfer {
                    collected.append(env)
                    if collected.count == 2 { break }
                }
            }
            return collected
        }

        try await clientManager.sendInputCommand(input)
        try clientManager.sendDataMessage(try DataChannelEnvelope.fileTransfer(.chunk(chunk), sessionID: sessionID))

        let collected = await withTaskGroup(of: [DataChannelEnvelope].self) { group in
            group.addTask { await hostCollectTask.value }
            group.addTask { try? await Task.sleep(nanoseconds: 3_000_000_000); return [] }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
        hostCollectTask.cancel()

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
        let fallbackTask = Task<InputCommandMessage?, Never> {
            for await env in hostManager.receiveDataMessages() {
                if env.kind == .inputCommand, let msg = try? env.decodeInputCommand() {
                    return msg
                }
            }
            return nil
        }
        try await clientManager.sendInputCommand(fallbackInput)
        let receivedFallback = await withTaskGroup(of: InputCommandMessage?.self) { group in
            group.addTask { await fallbackTask.value }
            group.addTask { try? await Task.sleep(nanoseconds: 2_000_000_000); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        fallbackTask.cancel()
        XCTAssertEqual(receivedFallback?.command, fallbackInput.command)
    }
}
#endif
