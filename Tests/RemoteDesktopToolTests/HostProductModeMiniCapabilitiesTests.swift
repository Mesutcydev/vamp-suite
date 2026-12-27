#if os(macOS)
import XCTest
@testable import HostApp
@testable import EncodeEngine
@testable import SharedModels
@testable import SharedProtocol

final class HostProductModeMiniCapabilitiesTests: XCTestCase {

    func testMiniAdvertisesBaselineAndHardwareGatedCapabilities() {
        let flags = HostProductMode.mini.advertisedCapabilities

        // Core baseline and Wave 2-3 capabilities always advertised by Sync (.mini).
        XCTAssertTrue(flags.contains(.supportsH264))
        XCTAssertTrue(flags.contains(.supportsDesktopControl))
        XCTAssertTrue(flags.contains(.supportsCursorShape))
        XCTAssertTrue(flags.contains(.supportsBinaryFraming))
        // QUIC is wired through QUICPeerConnectionProvider once the signed offer
        // advertises support; older clients still get the v1 TCP descriptor.
        XCTAssertTrue(flags.contains(.supportsQUICTransport))
        XCTAssertTrue(flags.contains(.supportsControlAuthV2))
        XCTAssertTrue(flags.contains(.supportsVideoFragmentation))
        XCTAssertTrue(flags.contains(.supportsCursorlessCapture))

        // Hardware-gated video capabilities mirror VideoEncoderCapabilities accurately.
        let hasHEVC = VideoEncoderCapabilities.supportsHardwareHEVCEncode
        let hasAV1 = VideoEncoderCapabilities.supportsHardwareAV1Encode
        let hasTextSharpness = hasHEVC && VideoEncoderCapabilities.supportsHardwareHEVC444Encode

        XCTAssertEqual(flags.contains(.supportsHEVC), hasHEVC)
        XCTAssertEqual(flags.contains(.supportsAV1), hasAV1)
        XCTAssertEqual(flags.contains(.supportsTextSharpness), hasTextSharpness)

        if #available(macOS 15.0, *) {
            let hasHDR10 = hasHEVC && VideoEncoderCapabilities.supportsHardwareHEVCMain10Encode
            XCTAssertEqual(flags.contains(.supportsHDR10), hasHDR10)
        } else {
            XCTAssertFalse(flags.contains(.supportsHDR10))
        }
    }

    func testMiniSupportedCodecsAlwaysIncludesH264AndGatesHEVCAndAV1OnHardware() {
        let codecs = HostProductMode.mini.supportedCodecs

        XCTAssertTrue(codecs.contains("h264"))
        XCTAssertEqual(codecs.contains("hevc"), VideoEncoderCapabilities.supportsHardwareHEVCEncode)
        XCTAssertEqual(codecs.contains("av1"), VideoEncoderCapabilities.supportsHardwareAV1Encode)
    }

    func testMiniSessionCapabilitiesDesktopControlAloneWithoutMacClientSpoof() {
        // An iOS/iPadOS Control client advertising .supportsDesktopControl (WITHOUT .supportsMacClient)
        // must get full desktop + multi-display without having to spoof .supportsMacClient.
        let desktopOnlyClient: HostCapabilityFlags = [.supportsH264, .supportsDesktopControl]
        let sessionFlags = HostProductMode.mini.sessionCapabilities(
            for: desktopOnlyClient,
            audioEnabled: false,
            terminalEnabled: false
        )

        XCTAssertTrue(sessionFlags.contains(.supportsDesktopControl))
        XCTAssertTrue(sessionFlags.contains(.supportsMultiDisplay))
        XCTAssertFalse(sessionFlags.contains(.supportsMacClient))
        XCTAssertFalse(sessionFlags.contains(.supportsAudioLater))
        XCTAssertFalse(sessionFlags.contains(.supportsTerminal))
        XCTAssertFalse(sessionFlags.contains(.supportsMultipleTerminals))
        XCTAssertFalse(sessionFlags.contains(.supportsTerminalChat))
        XCTAssertFalse(sessionFlags.contains(.supportsTaskPlans))
        XCTAssertFalse(sessionFlags.contains(.supportsWorkspaces))
        XCTAssertFalse(HostProductMode.mini.startsWithAppBrowser(for: desktopOnlyClient))

        // App-only clients without .supportsDesktopControl keep the app-browser handshake.
        let appStreamClient: HostCapabilityFlags = [.supportsH264, .supportsAppStreaming]
        let appOnlySessionFlags = HostProductMode.mini.sessionCapabilities(
            for: appStreamClient,
            audioEnabled: false,
            terminalEnabled: false
        )
        XCTAssertFalse(appOnlySessionFlags.contains(.supportsMultiDisplay))
        XCTAssertTrue(HostProductMode.mini.startsWithAppBrowser(for: appStreamClient))
    }

    func testMiniSessionCapabilitiesGatesAudioAndTerminalFlagsOnSettings() {
        let client: HostCapabilityFlags = [.supportsH264, .supportsDesktopControl]

        let audioOn = HostProductMode.mini.sessionCapabilities(
            for: client,
            audioEnabled: true,
            terminalEnabled: false
        )
        XCTAssertTrue(audioOn.contains(.supportsAudioLater))
        XCTAssertFalse(audioOn.contains(.supportsTerminal))

        let terminalOn = HostProductMode.mini.sessionCapabilities(
            for: client,
            audioEnabled: false,
            terminalEnabled: true
        )
        XCTAssertFalse(terminalOn.contains(.supportsAudioLater))
        XCTAssertTrue(terminalOn.contains(.supportsTerminal))
        XCTAssertTrue(terminalOn.contains(.supportsMultipleTerminals))
        XCTAssertTrue(terminalOn.contains(.supportsTerminalChat))
        XCTAssertTrue(terminalOn.contains(.supportsTaskPlans))
        XCTAssertTrue(terminalOn.contains(.supportsWorkspaces))
    }

    func testCapabilityNegotiatorRoundTripsAllSixNewFlagsAndV1BackwardCompat() throws {
        let sixNewFlags: HostCapabilityFlags = [
            .supportsAV1,
            .supportsBinaryFraming,
            .supportsQUICTransport,
            .supportsCursorShape,
            .supportsVirtualDisplayProfiles,
            .supportsTextSharpness
        ]
        let fullSet = HostCapabilityFlags([.supportsH264, .supportsHEVC, .supportsMultiDisplay]).union(sixNewFlags)

        // When both sides advertise all 6 new flags, negotiation enables every one.
        let negotiated = try XCTUnwrap(CapabilityNegotiator.negotiate(host: fullSet, client: fullSet))
        XCTAssertTrue(negotiated.supportsAV1)
        XCTAssertTrue(negotiated.supportsBinaryFraming)
        XCTAssertTrue(negotiated.supportsQUICTransport)
        XCTAssertTrue(negotiated.supportsCursorShape)
        XCTAssertTrue(negotiated.supportsVirtualDisplayProfiles)
        XCTAssertTrue(negotiated.supportsTextSharpness)

        // JSON encode/decode round-trip preserves all 6 flags.
        let encoded = try JSONEncoder().encode(negotiated)
        let decoded = try JSONDecoder().decode(NegotiatedCapabilities.self, from: encoded)
        XCTAssertEqual(decoded, negotiated)

        // Stable names round-trip all 6 new flags.
        let roundTrippedFlags = HostCapabilityFlags(stableNames: sixNewFlags.stableNames)
        XCTAssertEqual(roundTrippedFlags, sixNewFlags)

        // When client is a v1 peer omitting the 6 new flags, all 6 negotiate to false.
        let v1Peer: HostCapabilityFlags = [.supportsH264, .supportsMultiDisplay]
        let asymmetric = try XCTUnwrap(CapabilityNegotiator.negotiate(host: fullSet, client: v1Peer))
        XCTAssertFalse(asymmetric.supportsAV1)
        XCTAssertFalse(asymmetric.supportsBinaryFraming)
        XCTAssertFalse(asymmetric.supportsQUICTransport)
        XCTAssertFalse(asymmetric.supportsCursorShape)
        XCTAssertFalse(asymmetric.supportsVirtualDisplayProfiles)
        XCTAssertFalse(asymmetric.supportsTextSharpness)

        // Legacy v1 JSON payload missing all optional flags decodes cleanly with false defaults.
        let legacyV1JSON = Data("""
        {
            "videoCodec": "h264",
            "supportsMultiDisplay": true,
            "supportsAudio": false,
            "supportsMacClient": false
        }
        """.utf8)
        let legacyDecoded = try JSONDecoder().decode(NegotiatedCapabilities.self, from: legacyV1JSON)
        XCTAssertEqual(legacyDecoded.videoCodec, .h264)
        XCTAssertTrue(legacyDecoded.supportsMultiDisplay)
        XCTAssertFalse(legacyDecoded.supportsAudio)
        XCTAssertFalse(legacyDecoded.supportsMacClient)
        XCTAssertFalse(legacyDecoded.supportsAV1)
        XCTAssertFalse(legacyDecoded.supportsBinaryFraming)
        XCTAssertFalse(legacyDecoded.supportsQUICTransport)
        XCTAssertFalse(legacyDecoded.supportsCursorShape)
        XCTAssertFalse(legacyDecoded.supportsVirtualDisplayProfiles)
        XCTAssertFalse(legacyDecoded.supportsTextSharpness)
    }
}
#endif
