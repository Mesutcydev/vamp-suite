import Foundation
import SharedModels
import SharedProtocol
import TransportWebRTC
import XCTest

@MainActor
private final class RecordingWebRTCSessionManager: WebRTCSessionManaging {
    var sentInputCommands: [InputCommandMessage] = []

    var connectionState: ConnectionState { .connected }
    var peerConnectionState: PeerConnectionState { .connected }
    var dataChannelState: DataChannelState { .open }
    var mediaChannelReadiness: MediaChannelReadiness {
        MediaChannelReadiness(dataChannelState: .open, videoTrackAttached: true, audioTrackAttached: false)
    }
    var streamDiagnostics: StreamDiagnostics { StreamDiagnostics() }
    var videoFrameSubscriberCount: Int { 0 }

    func prepareSession(id: UUID, role: WebRTCSessionRole) async throws {}
    func createOffer(sessionID: UUID, qualityPreset: StreamQualityPreset, displayID: String?) async throws -> SessionOfferMessage {
        throw URLError(.unsupportedURL)
    }
    func applyRemoteOffer(_ message: SessionOfferMessage) async throws -> SessionAnswerMessage {
        throw URLError(.unsupportedURL)
    }
    func applyRemoteAnswer(_ message: SessionAnswerMessage) async throws {}
    func addRemoteCandidate(_ message: ICECandidateMessage) async throws {}
    func closeSession() async {}
    func sendInputCommand(_ message: InputCommandMessage) async throws {
        sentInputCommands.append(message)
    }
    func sendDataMessage(_ message: DataChannelEnvelope) throws {}
    func configureControlChannelAuth(sessionTokenHex: String?) {}
    func receiveDataMessages() -> AsyncStream<DataChannelEnvelope> {
        AsyncStream { $0.finish() }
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
        AsyncStream { $0.finish() }
    }
    func dataChannelStateUpdates() -> AsyncStream<DataChannelState> {
        AsyncStream { $0.finish() }
    }
    func videoChannelStateUpdates() -> AsyncStream<DataChannelState> {
        AsyncStream { $0.finish() }
    }
}

@MainActor
final class MacRemoteInputControllerTests: XCTestCase {
    func testKeyUpStillSendsWhenInputIsDisabled() async {
        guard MacDistributionPolicy.allowsRemoteChanges else { return }
        let manager = RecordingWebRTCSessionManager()
        let controller = MacRemoteInputController(sessionManager: manager)
        controller.sessionID = UUID()
        controller.isEnabled = false

        controller.keyEvent(keyCode: 55, action: .down, modifiers: [.command])
        controller.keyEvent(keyCode: 55, action: .up, modifiers: [])

        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(manager.sentInputCommands.count, 1)
        if case .key(let keyCmd)? = manager.sentInputCommands.first?.command {
            XCTAssertEqual(keyCmd.keyCode, 55)
            XCTAssertEqual(keyCmd.action, .up)
            XCTAssertTrue(keyCmd.modifiers.isEmpty)
        } else {
            XCTFail("Expected only the .up key release to be sent when disabled")
        }
    }

    func testPointerButtonUpStillSendsWhenInputIsDisabled() async {
        guard MacDistributionPolicy.allowsRemoteChanges else { return }
        let manager = RecordingWebRTCSessionManager()
        let controller = MacRemoteInputController(sessionManager: manager)
        controller.sessionID = UUID()
        controller.updateViewGeometry(size: CGSize(width: 800, height: 600), pixelScale: 2)
        controller.updateMapping(
            display: DisplayDescriptor(
                id: "main",
                name: "Main",
                frame: DesktopRect(origin: DesktopPoint(x: 0, y: 0), size: DesktopSize(width: 1920, height: 1080)),
                pixelSize: DesktopSize(width: 1920, height: 1080),
                scaleFactor: 1,
                isPrimary: true,
                isActive: true
            ),
            streamConfiguration: nil
        )
        controller.isEnabled = false

        controller.pointerButton(.left, action: .down, at: CGPoint(x: 100, y: 100))
        controller.pointerButton(.left, action: .up, at: CGPoint(x: 100, y: 100))

        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(manager.sentInputCommands.count, 1)
        if case .pointerButton(let buttonCmd)? = manager.sentInputCommands.first?.command {
            XCTAssertEqual(buttonCmd.button, .left)
            XCTAssertEqual(buttonCmd.action, .up)
        } else {
            XCTFail("Expected only the .up pointer release to be sent when disabled")
        }
    }
}
