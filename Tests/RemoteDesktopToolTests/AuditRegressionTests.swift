import CryptoKit
import Foundation
import XCTest
@testable import Discovery
@testable import InputControl
@testable import Permissions
@testable import SharedModels
@testable import SharedProtocol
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
}
