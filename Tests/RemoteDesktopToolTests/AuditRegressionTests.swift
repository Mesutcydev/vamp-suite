import CryptoKit
import Foundation
import XCTest
@testable import ClientiOS
@testable import Discovery
@testable import InputControl
@testable import Permissions
@testable import SharedModels
@testable import SharedProtocol
@testable import SharedUtilities
@testable import TransportWebRTC

final class AuditRegressionTests: XCTestCase {

    func testScrollValidationRejectsNaNAndInfinity() {
        let nanScroll = InputCommand.scroll(ScrollCommand(deltaX: .nan, deltaY: 1, isPrecise: true))
        let infScroll = InputCommand.scroll(ScrollCommand(deltaX: 0, deltaY: .infinity, isPrecise: false))
        let validScroll = InputCommand.scroll(ScrollCommand(deltaX: 12.5, deltaY: -8.0, isPrecise: true))

        XCTAssertNotNil(InputCommandValidation.validateContent(nanScroll))
        XCTAssertNotNil(InputCommandValidation.validateContent(infScroll))
        XCTAssertNil(InputCommandValidation.validateContent(validScroll))
    }

    func testTerminalOpenWireDecodingSanitizesStartupCommandAndCapsFields() throws {
        let sessionID = UUID()
        let terminalID = UUID()
        let oversized = String(repeating: "x", count: TerminalOpenMessage.maxStartupCommandLength + 200)
        let rawJSON = """
        {
          "sessionID": "\(sessionID.uuidString)",
          "terminalID": "\(terminalID.uuidString)",
          "cols": 80,
          "rows": 24,
          "startupCommand": "echo ok\\nrm -rf /\\r\(oversized)",
          "launchArguments": [\(Array(repeating: "\"arg\"", count: 40).joined(separator: ","))]
        }
        """
        let decoded = try JSONDecoder().decode(TerminalOpenMessage.self, from: Data(rawJSON.utf8))
        let cmd = try XCTUnwrap(decoded.startupCommand)
        XCTAssertFalse(cmd.contains("\n"))
        XCTAssertFalse(cmd.contains("\r"))
        XCTAssertLessThanOrEqual(cmd.count, TerminalOpenMessage.maxStartupCommandLength)
        XCTAssertEqual(decoded.launchArguments.count, 32)
    }

    func testClipboardSyncWireDecodingEnforcesMaxLength() throws {
        let sessionID = UUID()
        let oversized = String(repeating: "a", count: ClipboardSyncMessage.maxContentLength + 500)
        let rawJSON = """
        {
          "sessionID": "\(sessionID.uuidString)",
          "text": "\(oversized)",
          "source": "client"
        }
        """
        let decoded = try JSONDecoder().decode(ClipboardSyncMessage.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.text.count, ClipboardSyncMessage.maxContentLength)
    }

    func testSessionTokenSealingOpensNonZeroStartIndexSlice() throws {
        let recipient = P256.KeyAgreement.PrivateKey()
        let plaintext = Data("session-secret-token".utf8)
        let sealed = try SessionTokenSealing.seal(plaintext, to: recipient.publicKey)
        // Wrap with a prefix so the slice has a non-zero startIndex.
        var padded = Data([0xAA, 0xBB, 0xCC])
        padded.append(sealed)
        let slice = padded[3...]
        XCTAssertEqual(slice.startIndex, 3)

        let opened = SessionTokenSealing.open(slice, with: recipient)
        XCTAssertEqual(opened, plaintext)
    }

    func testFileTransferSanitizerHandlesTruncationOrderAndZeroWidthScalars() {
        // 125 underscores followed by "a" must not become 120 underscores after truncation.
        let underscoresPlusA = String(repeating: "_", count: 125) + "a"
        XCTAssertEqual(FileTransferSanitizer.sanitizeFileName(underscoresPlusA), "transfer.bin")

        // Zero-width space and BOM must be stripped.
        let zeroWidth = "hello\u{200B}world\u{FEFF}.txt"
        XCTAssertEqual(FileTransferSanitizer.sanitizeFileName(zeroWidth), "helloworld.txt")
    }

    func testDataChannelEnvelopeRejectsNonHexTokens() throws {
        let env = try DataChannelEnvelope.ping(PingMessage())
        XCTAssertNil(env.authenticated(using: "+a+b", counter: 1))
        XCTAssertNil(env.authenticated(using: "not-hex!!", counter: 1))

        let validToken = String(repeating: "ab", count: 32)
        let signed = try XCTUnwrap(env.authenticated(using: validToken, counter: 1))
        XCTAssertTrue(signed.hasValidAuthentication(sessionTokenHex: validToken))
        XCTAssertFalse(signed.hasValidAuthentication(sessionTokenHex: String(repeating: "cd", count: 32)))
    }

    @MainActor
    func testClientReconnectCoordinatorRetainsDelegateAndRetriesImmediately() async {
        let webRTC = InProcessWebRTCSessionManager(name: "test-client")
        let signaling = InProcessSessionSignaling(role: .client, peerID: UUID(), displayName: "Test Mac")
        let layoutVM = DisplayLayoutViewModel()
        let coordinator = ClientReconnectCoordinator(
            webRTCSessionManager: webRTC,
            signalingService: signaling,
            displayLayoutViewModel: layoutVM,
            isMacClient: true,
            backoffConfiguration: ReconnectBackoff.Configuration(
                baseDelay: 5.0,
                maxDelay: 10.0,
                multiplier: 2.0,
                jitterFraction: 0,
                maxAttempts: 3
            )
        )

        let expectation = expectation(description: "onPerformReconnect invoked immediately on retryNow")
        var callCount = 0
        coordinator.onPerformReconnect = {
            callCount += 1
            expectation.fulfill()
        }

        coordinator.retryNow()
        XCTAssertTrue(coordinator.isReconnecting)

        // Must fire immediately without waiting for the 5.0s baseDelay backoff.
        await fulfillment(of: [expectation], timeout: 1.0)
        // Allow ReconnectManager's connectionRestored -> reconnectDidSucceed MainActor hop to complete.
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(callCount, 1)
        XCTAssertFalse(coordinator.isReconnecting)
        XCTAssertEqual(coordinator.reconnectStatus.phase, .connected)
    }

    @MainActor
    func testReconnectManagerDoesNotFakeSuccessWhenDelegateIsNil() async {
        let manager = ReconnectManager(
            configuration: ReconnectBackoff.Configuration(
                baseDelay: 0.01,
                maxDelay: 0.01,
                multiplier: 1.0,
                jitterFraction: 0,
                maxAttempts: 2
            )
        )
        manager.retryNow(reason: "Test")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(manager.status.phase, .gaveUp)
    }
}
