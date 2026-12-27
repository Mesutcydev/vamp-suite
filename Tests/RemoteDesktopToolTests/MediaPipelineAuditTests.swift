import XCTest
import Foundation
@testable import EncodeEngine
@testable import TransportWebRTC
@testable import SharedProtocol
@testable import SharedModels
@testable import InputControl
@testable import Diagnostics
#if os(macOS)
@testable import HostApp
#endif

final class MediaPipelineAuditTests: XCTestCase {

    // MARK: - EncoderConfiguration & AdaptiveStreamingController

    func testEncoderConfigurationPerformanceH264HDR10ScalingAndAV1Multiplier() {
        // .performance H.264 uses Main profile (never Baseline).
        XCTAssertEqual(
            EncoderConfiguration.profileLevel(for: .h264, preset: .performance),
            "H264_Main_AutoLevel"
        )
        let perfConfig = EncoderConfiguration.forPreset(.performance, codec: .h264, width: 1920, height: 1080)
        XCTAssertEqual(perfConfig.profileLevel, "H264_Main_AutoLevel")

        // HDR10 10-bit bitrate scaling applies 1.20x headroom over SDR.
        let sdrHEVC = EncoderConfiguration.bitrate(
            for: .balanced,
            width: 1920,
            height: 1080,
            codec: .hevc,
            dynamicRange: .sdr
        )
        let hdrHEVC = EncoderConfiguration.bitrate(
            for: .balanced,
            width: 1920,
            height: 1080,
            codec: .hevc,
            dynamicRange: .hdr10
        )
        XCTAssertEqual(Double(hdrHEVC) / Double(sdrHEVC), 1.20, accuracy: 0.01)
        XCTAssertEqual(
            EncoderConfiguration.profileLevel(for: .hevc, preset: .balanced, dynamicRange: .hdr10),
            "HEVC_Main10_AutoLevel"
        )

        // AV1 codec multiplier applies 0.60x relative to H.264 (1.0x).
        let h264Bitrate = EncoderConfiguration.bitrate(
            for: .balanced,
            width: 1920,
            height: 1080,
            codec: .h264,
            dynamicRange: .sdr
        )
        let av1Bitrate = EncoderConfiguration.bitrate(
            for: .balanced,
            width: 1920,
            height: 1080,
            codec: .av1,
            dynamicRange: .sdr
        )
        XCTAssertEqual(Double(av1Bitrate) / Double(h264Bitrate), 0.60, accuracy: 0.01)
        XCTAssertEqual(
            EncoderConfiguration.profileLevel(for: .av1, preset: .quality, dynamicRange: .hdr10),
            "AV1_Main10_AutoLevel"
        )
    }

    func testAdaptiveStreamingControllerResetsQuietForFrameRateOnCongestionCut() {
        var controller = AdaptiveStreamingController(initialBitrate: 12_000_000, preferredFrameRate: 60)
        var now: TimeInterval = 0

        // Trigger severe loss to drop FPS from 60 -> 30.
        now += 1.0
        _ = controller.observe(bufferedBytes: 0, lossPermille: 120, now: now)
        now += 1.0
        let dropDecision = controller.observe(bufferedBytes: 0, lossPermille: 120, now: now)
        XCTAssertEqual(dropDecision.frameRateLimit, 30)
        XCTAssertEqual(controller.currentFrameRate, 30)

        // Accumulate 19 quiet samples (one shy of the 20 needed for FPS restore), advancing past 5s cooldown.
        for _ in 0..<19 {
            now += 0.5
            let d = controller.observe(bufferedBytes: 0, lossPermille: 0, now: now)
            XCTAssertNil(d.frameRateLimit)
        }

        // Now trigger a moderate congestion bitrate cut (3 congested samples with >=1s interval).
        var cutDecision = AdaptiveStreamingDecision()
        for _ in 0..<3 {
            now += 0.5
            cutDecision = controller.observe(bufferedBytes: 0, lossPermille: 40, now: now)
        }
        XCTAssertNotNil(cutDecision.targetBitrate, "Expected bitrate cut on congestion")
        XCTAssertNil(cutDecision.frameRateLimit, "FPS must not jump up on a congestion cut tick")
        XCTAssertEqual(controller.currentFrameRate, 30)

        // Because quietForFrameRate was reset to 0 on the congestion cut, the next several
        // quiet samples must NOT immediately restore FPS to 60.
        for _ in 0..<10 {
            now += 0.5
            let afterCut = controller.observe(bufferedBytes: 0, lossPermille: 0, now: now)
            XCTAssertNil(afterCut.frameRateLimit)
            XCTAssertEqual(controller.currentFrameRate, 30)
        }
    }

    // MARK: - VideoFrameData AV1 Wire Round-Trip

    func testVideoFrameDataAV1WireRoundTrip() throws {
        let original = VideoFrameData(
            codec: .av1,
            data: Data([0x12, 0x00, 0x0A, 0x0B, 0x0C, 0x0D]),
            isKeyframe: true,
            presentationTimestamp: 42.125,
            width: 2560,
            height: 1440,
            sequenceNumber: 1234,
            parameterSets: Data([0x81, 0x04, 0x0C]),
            dynamicRange: .hdr10,
            displayID: 2
        )

        let encoded = original.wireEncode()
        let decoded = try VideoFrameData.wireDecode(encoded)

        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.codec, .av1)
        XCTAssertEqual(decoded.dynamicRange, .hdr10)
        XCTAssertEqual(decoded.displayID, 2)
    }

    // MARK: - OpusAudioCodec Reset & Multi-Frame Head-Index Processing

    func testOpusAudioCodecResetAndMultiFrameHeadIndexProcessing() throws {
        let sampleRate = 48_000
        let channels = 2
        let samplesPerFrame = (sampleRate / 50) * channels // 20 ms = 1920 interleaved floats

        let encoder = try XCTUnwrap(OpusAudioEncoder(sampleRate: sampleRate, channelCount: channels))
        let decoder = try XCTUnwrap(OpusAudioDecoder(sampleRate: sampleRate, channelCount: channels))

        // Generate 6.5 frames of 440 Hz stereo sine wave.
        func makeSinePCM(sampleCount: Int, startFrameIndex: Int = 0) -> [Float] {
            var pcm = [Float](repeating: 0, count: sampleCount)
            for i in 0..<(sampleCount / channels) {
                let t = Double(startFrameIndex + i) / Double(sampleRate)
                let sample = Float(sin(2.0 * Double.pi * 440.0 * t) * 0.4)
                pcm[i * 2] = sample
                pcm[i * 2 + 1] = sample
            }
            return pcm
        }

        let sixAndHalfFrames = makeSinePCM(sampleCount: samplesPerFrame * 6 + samplesPerFrame / 2)
        let firstBatch = encoder.encode(sixAndHalfFrames)
        XCTAssertEqual(firstBatch.count, 6)
        XCTAssertEqual(encoder.pendingSampleCount, samplesPerFrame / 2)

        // Feed the remaining half-frame to complete the 7th packet across head-index compaction.
        let trailingHalf = makeSinePCM(sampleCount: samplesPerFrame / 2, startFrameIndex: (samplesPerFrame * 6 + samplesPerFrame / 2) / channels)
        let secondBatch = encoder.encode(trailingHalf)
        XCTAssertEqual(secondBatch.count, 1)
        XCTAssertEqual(encoder.pendingSampleCount, 0)

        let allPackets = firstBatch + secondBatch
        XCTAssertEqual(allPackets.count, 7)
        for packet in allPackets {
            let decoded = try XCTUnwrap(decoder.decode(packet))
            XCTAssertEqual(decoded.count, samplesPerFrame)
            XCTAssertTrue(decoded.allSatisfy(\.isFinite))
        }

        // Feed partial samples, reset both encoder and decoder, and verify clean recovery.
        let partialResult = encoder.encode(makeSinePCM(sampleCount: 400))
        XCTAssertTrue(partialResult.isEmpty)
        XCTAssertEqual(encoder.pendingSampleCount, 400)

        encoder.reset()
        decoder.reset()
        XCTAssertEqual(encoder.pendingSampleCount, 0)

        let afterResetPackets = encoder.encode(makeSinePCM(sampleCount: samplesPerFrame))
        XCTAssertEqual(afterResetPackets.count, 1)
        let decodedAfterReset = try XCTUnwrap(decoder.decode(afterResetPackets[0]))
        XCTAssertEqual(decodedAfterReset.count, samplesPerFrame)
    }

    // MARK: - CursorStateMessage, VirtualDisplay, ClipboardAck, FrameTimingMetadata

    func testCursorStateMessageCursorShapeRoundTripAndBackwardCompatDecode() throws {
        let withShape = CursorStateMessage(
            displayID: "display-1",
            position: DesktopPoint(x: 320, y: 180),
            isVisible: true,
            cursorShape: CursorShape.ibeam.rawValue
        )
        let encoded = try JSONEncoder().encode(withShape)
        let decoded = try JSONDecoder().decode(CursorStateMessage.self, from: encoded)
        XCTAssertEqual(decoded, withShape)
        XCTAssertEqual(decoded.resolvedCursorShape, .ibeam)

        // Backward-compat decode when cursorShape is omitted by v1 peers.
        let legacyJSON = Data("""
        {
            "displayID": "display-1",
            "position": { "x": 10.5, "y": 20.5 },
            "isVisible": true
        }
        """.utf8)
        let legacyDecoded = try JSONDecoder().decode(CursorStateMessage.self, from: legacyJSON)
        XCTAssertEqual(legacyDecoded.displayID, "display-1")
        XCTAssertEqual(legacyDecoded.position, DesktopPoint(x: 10.5, y: 20.5))
        XCTAssertTrue(legacyDecoded.isVisible)
        XCTAssertNil(legacyDecoded.cursorShape)
        XCTAssertNil(legacyDecoded.resolvedCursorShape)
    }

    func testVirtualDisplayClipboardAckAndFrameTimingMetadataCodableRoundTrips() throws {
        let sessionID = UUID()

        // VirtualDisplayProfilePreset / Request / Result
        for preset in VirtualDisplayProfilePreset.allCases {
            let encodedPreset = try JSONEncoder().encode(preset)
            let decodedPreset = try JSONDecoder().decode(VirtualDisplayProfilePreset.self, from: encodedPreset)
            XCTAssertEqual(decodedPreset, preset)
        }

        let vdRequest = VirtualDisplayProfileRequest(
            sessionID: sessionID,
            preset: .iPhoneDuo,
            pixelWidth: 2208,
            pixelHeight: 1840,
            scaleFactor: 2.0,
            refreshRate: 60.0,
            hiDPI: true
        )
        XCTAssertTrue(vdRequest.isValid)
        let decodedVDRequest = try JSONDecoder().decode(
            VirtualDisplayProfileRequest.self,
            from: try JSONEncoder().encode(vdRequest)
        )
        XCTAssertEqual(decodedVDRequest, vdRequest)

        let vdResult = VirtualDisplayProfileResult(
            requestID: vdRequest.requestID,
            sessionID: sessionID,
            accepted: true,
            displayID: "77",
            appliedPixelWidth: 2208,
            appliedPixelHeight: 1840,
            appliedScaleFactor: 2.0,
            reason: nil
        )
        let decodedVDResult = try JSONDecoder().decode(
            VirtualDisplayProfileResult.self,
            from: try JSONEncoder().encode(vdResult)
        )
        XCTAssertEqual(decodedVDResult, vdResult)

        // ClipboardAckMessage
        let ack = ClipboardAckMessage(
            sessionID: sessionID,
            changeID: UUID(),
            source: "host",
            accepted: false,
            byteCount: 128,
            reason: "view-only"
        )
        let decodedAck = try JSONDecoder().decode(
            ClipboardAckMessage.self,
            from: try JSONEncoder().encode(ack)
        )
        XCTAssertEqual(decodedAck, ack)

        // FrameTimingMetadata
        let timing = FrameTimingMetadata(
            frameIndex: 55,
            displayID: 1,
            captureTimestampMs: 1000.0,
            encodeStartTimestampMs: 1001.0,
            encodeCompleteTimestampMs: 1004.5,
            wireSendTimestampMs: 1005.0,
            wireReceiveTimestampMs: 1012.0,
            decodeCompleteTimestampMs: 1015.0,
            presentTimestampMs: 1018.5,
            isKeyframe: true,
            encodedByteCount: 14_320
        )
        let decodedTiming = try JSONDecoder().decode(
            FrameTimingMetadata.self,
            from: try JSONEncoder().encode(timing)
        )
        XCTAssertEqual(decodedTiming, timing)
        XCTAssertEqual(decodedTiming.encodeDurationMs ?? -1, 3.5, accuracy: 0.001)
        XCTAssertEqual(decodedTiming.wireDurationMs ?? -1, 7.0, accuracy: 0.001)
        XCTAssertEqual(decodedTiming.decodeDurationMs ?? -1, 3.0, accuracy: 0.001)
        XCTAssertEqual(decodedTiming.presentDurationMs ?? -1, 3.5, accuracy: 0.001)
        XCTAssertEqual(decodedTiming.endToEndDurationMs ?? -1, 18.5, accuracy: 0.001)
    }

    // MARK: - InputCommandValidation & InputCoordinateTranslator

    func testInputCommandValidationCtrlDUAllowedCmdShiftQWBlockedAndByteBounds() {
        // Ctrl+D (keyCode 2) and Ctrl+U (keyCode 32) are allowed for terminal editing.
        XCTAssertNil(InputCommandValidation.validateContent(.key(KeyCommand(keyCode: 2, action: .down, modifiers: .control))))
        XCTAssertNil(InputCommandValidation.validateContent(.key(KeyCommand(keyCode: 32, action: .down, modifiers: .control))))

        // Cmd+Shift+Q (keyCode 12) and Cmd+Shift+W (keyCode 13) remain blocked.
        XCTAssertNotNil(InputCommandValidation.validateContent(.key(KeyCommand(keyCode: 12, action: .down, modifiers: [.command, .shift]))))
        XCTAssertNotNil(InputCommandValidation.validateContent(.key(KeyCommand(keyCode: 13, action: .down, modifiers: [.command, .shift]))))

        // Emoji ZWJ string with < 2000 Swift Characters but > 8000 UTF-8 bytes / > 4000 UTF-16 units is rejected.
        let familyEmoji = "👨‍👩‍👧‍👦" // 25 UTF-8 bytes, 11 UTF-16 units, 1 Character
        let oversizedByBytes = String(repeating: familyEmoji, count: 400) // 400 chars, 10,000 UTF-8 bytes, 4,400 UTF-16 units
        XCTAssertLessThan(oversizedByBytes.count, 2_000)
        XCTAssertGreaterThan(oversizedByBytes.utf8.count, 8_000)
        XCTAssertNotNil(InputCommandValidation.validateContent(.text(TextInputCommand(text: oversizedByBytes))))

        // Reasonable emoji text inside byte limits passes.
        let allowedEmoji = String(repeating: familyEmoji, count: 10)
        XCTAssertNil(InputCommandValidation.validateContent(.text(TextInputCommand(text: allowedEmoji))))
    }

    func testInputCoordinateTranslatorClampExclusiveRightBottomBounds() {
        let rect = DesktopRect(
            origin: DesktopPoint(x: 100, y: 200),
            size: DesktopSize(width: 800, height: 600)
        )

        // Right/bottom edge clamps to exclusive maxX - 1 (899) and maxY - 1 (799).
        let moveBeyondMax = InputCommand.pointerMove(
            PointerMoveCommand(location: DesktopPoint(x: 900, y: 800), displayID: "1", isAbsolute: true)
        )
        if case .pointerMove(let clamped) = InputCoordinateTranslator.clamp(moveBeyondMax, to: rect) {
            XCTAssertEqual(clamped.location, DesktopPoint(x: 899, y: 799))
        } else {
            XCTFail("Expected pointerMove")
        }

        let moveBelowMin = InputCommand.pointerMove(
            PointerMoveCommand(location: DesktopPoint(x: 50, y: 150), displayID: "1", isAbsolute: true)
        )
        if case .pointerMove(let clamped) = InputCoordinateTranslator.clamp(moveBelowMin, to: rect) {
            XCTAssertEqual(clamped.location, DesktopPoint(x: 100, y: 200))
        } else {
            XCTFail("Expected pointerMove")
        }

        let buttonBeyondMax = InputCommand.pointerButton(
            PointerButtonCommand(button: .left, action: .down, location: DesktopPoint(x: 1200, y: 950), displayID: "1")
        )
        if case .pointerButton(let clamped) = InputCoordinateTranslator.clamp(buttonBeyondMax, to: rect) {
            XCTAssertEqual(clamped.location, DesktopPoint(x: 899, y: 799))
        } else {
            XCTFail("Expected pointerButton")
        }
    }

    // MARK: - FrameLatencyTracker

    func testFrameLatencyTrackerP50AndP95AccuracyAcrossStages() {
        let tracker = FrameLatencyTracker(windowSize: 64)

        // Feed 21 frames with deterministic durations:
        // capture->encode: 1..21 ms
        // encode->wire:    2..42 ms
        // wire->decode:    1..21 ms
        // decode->present: 1..21 ms
        // endToEnd:        5..105 ms
        for i in 1...21 {
            let seq = UInt64(i)
            let base = Double(i) * 10.0
            let stepSec = Double(i) / 1000.0
            tracker.recordStage(.capture, sequenceNumber: seq, timestamp: base)
            tracker.recordStage(.encode, sequenceNumber: seq, timestamp: base + stepSec)
            tracker.recordStage(.wire, sequenceNumber: seq, timestamp: base + stepSec * 3.0)
            tracker.recordStage(.decode, sequenceNumber: seq, timestamp: base + stepSec * 4.0)
            tracker.recordStage(.present, sequenceNumber: seq, timestamp: base + stepSec * 5.0)
        }

        let snap = tracker.snapshot()
        XCTAssertEqual(snap.totalFramesTracked, 21)

        // Sorted [1..21]: p50 index = 0.50 * 20 = 10 -> value 11.0; p95 index = 0.95 * 20 = 19 -> value 20.0.
        XCTAssertEqual(snap.captureToEncode?.p50Ms ?? -1, 11.0, accuracy: 0.01)
        XCTAssertEqual(snap.captureToEncode?.p95Ms ?? -1, 20.0, accuracy: 0.01)
        XCTAssertEqual(snap.encodeToWire?.p50Ms ?? -1, 22.0, accuracy: 0.01)
        XCTAssertEqual(snap.encodeToWire?.p95Ms ?? -1, 40.0, accuracy: 0.01)
        XCTAssertEqual(snap.wireToDecode?.p50Ms ?? -1, 11.0, accuracy: 0.01)
        XCTAssertEqual(snap.wireToDecode?.p95Ms ?? -1, 20.0, accuracy: 0.01)
        XCTAssertEqual(snap.decodeToPresent?.p50Ms ?? -1, 11.0, accuracy: 0.01)
        XCTAssertEqual(snap.decodeToPresent?.p95Ms ?? -1, 20.0, accuracy: 0.01)
        XCTAssertEqual(snap.endToEnd?.p50Ms ?? -1, 55.0, accuracy: 0.01)
        XCTAssertEqual(snap.endToEnd?.p95Ms ?? -1, 100.0, accuracy: 0.01)
    }

    // MARK: - PersistentEventLogStore & SupportBundleExporter

    func testPersistentEventLogStoreRedactionSizeCap0600AndSupportBundleExport() async throws {
        XCTAssertEqual(PersistentEventLogStore.defaultMaxTotalBytes, 2 * 1024 * 1024)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vamp-diag-audit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let capBytes: UInt64 = 8_192
        let store = PersistentEventLogStore(directory: dir, maxTotalBytes: capBytes)

        await store.append(EventLogItem(
            severity: .warning,
            category: "Auth",
            message: "Handshake failed password=hunter2 token=deadbeef01234567 Bearer super_secret_jwt",
            metadata: ["sessionToken": "cafebabe9999", "peer": "mac-mini"]
        ))

        // Write enough entries to force ring rotation and confirm disk cap holds.
        let padding = String(repeating: "x", count: 300)
        for idx in 0..<40 {
            await store.append(EventLogItem(
                severity: .info,
                category: "Stream",
                message: "Frame \(idx) \(padding)"
            ))
        }

        let diskUsage = await store.currentDiskUsageBytes()
        XCTAssertGreaterThan(diskUsage, 0)
        XCTAssertLessThanOrEqual(diskUsage, capBytes)

        let logAttrs = try FileManager.default.attributesOfItem(atPath: store.logFileURL.path)
        XCTAssertEqual(((logAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)

        let recent = await store.recentItems(limit: 100)
        let authItem = try XCTUnwrap(recent.first(where: { $0.category == "Auth" }))
        XCTAssertFalse(authItem.message.contains("hunter2"))
        XCTAssertFalse(authItem.message.contains("deadbeef01234567"))
        XCTAssertFalse(authItem.message.contains("super_secret_jwt"))
        XCTAssertEqual(authItem.metadata["sessionToken"], "[REDACTED]")
        XCTAssertEqual(authItem.metadata["peer"], "mac-mini")

        // Export support bundle and validate JSON structure, redaction, and 0o600 permissions.
        let tracker = FrameLatencyTracker(windowSize: 16)
        tracker.recordDurations(captureToEncodeMs: 3.0, encodeToWireMs: 4.0, wireToDecodeMs: 2.0, decodeToPresentMs: 1.5, endToEndMs: 10.5)

        let exporter = SupportBundleExporter()
        let sessionID = UUID()
        let bundleURL = try await exporter.export(
            sessionID: sessionID,
            peer: SupportBundlePeerMetadata(
                displayName: "Studio Mac",
                role: "host",
                extra: ["apiKey": "plain-api-key", "secret": "topsecret", "codec": "hevc"]
            ),
            latencyTracker: tracker,
            eventLogStore: store,
            destinationDirectory: dir
        )

        let bundleAttrs = try FileManager.default.attributesOfItem(atPath: bundleURL.path)
        XCTAssertEqual(((bundleAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)

        let bundleData = try Data(contentsOf: bundleURL)
        let bundleText = String(decoding: bundleData, as: UTF8.self)
        XCTAssertFalse(bundleText.contains("topsecret"))
        XCTAssertFalse(bundleText.contains("hunter2"))
        XCTAssertFalse(bundleText.contains("cafebabe9999"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedBundle = try decoder.decode(SupportBundlePayload.self, from: bundleData)
        XCTAssertEqual(decodedBundle.schemaVersion, 1)
        XCTAssertEqual(decodedBundle.sessionID, sessionID.uuidString)
        XCTAssertEqual(decodedBundle.peer?.extra["secret"], "[REDACTED]")
        XCTAssertEqual(decodedBundle.peer?.extra["codec"], "hevc")
        XCTAssertEqual(decodedBundle.latency?.endToEnd?.p50Ms ?? -1, 10.5, accuracy: 0.01)
        XCTAssertFalse(decodedBundle.events.isEmpty)
    }

    // MARK: - ClamshellVirtualDisplayService Profile Resolution (Non-GUI)

    #if os(macOS)
    @MainActor
    func testClamshellVirtualDisplayServiceProfileResolutionFromPresets() {
        let service = ClamshellVirtualDisplayService()
        XCTAssertFalse(service.isActive)
        XCTAssertNil(service.activeDisplayID)
        XCTAssertEqual(service.activeProfile, .widescreen16x9)
        XCTAssertEqual(service.activePixelSize.width, 3840)
        XCTAssertEqual(service.activePixelSize.height, 2160)
        XCTAssertEqual(service.activeScaleFactor, 2.0)

        let sessionID = UUID()
        for preset in VirtualDisplayProfilePreset.allCases {
            let req = VirtualDisplayProfileRequest(sessionID: sessionID, preset: preset)
            XCTAssertEqual(req.pixelWidth, preset.defaultPixelWidth)
            XCTAssertEqual(req.pixelHeight, preset.defaultPixelHeight)
            XCTAssertEqual(req.scaleFactor, preset.defaultScaleFactor)
            XCTAssertTrue(req.isValid)
            XCTAssertEqual(req.sanitized.pixelWidth % 2, 0)
            XCTAssertEqual(req.sanitized.pixelHeight % 2, 0)
        }

        // Out-of-bounds odd custom dimensions clamp to valid even encoder dimensions.
        let oddCustom = VirtualDisplayProfileRequest(
            sessionID: sessionID,
            preset: .custom,
            pixelWidth: 9999,
            pixelHeight: 333,
            scaleFactor: 5.0,
            refreshRate: 240.0
        )
        XCTAssertFalse(oddCustom.isValid)
        let sanitized = oddCustom.sanitized
        XCTAssertTrue(sanitized.isValid)
        XCTAssertEqual(sanitized.pixelWidth, VirtualDisplayProfileRequest.maxPixelDimension)
        XCTAssertEqual(sanitized.pixelHeight, 332)
        XCTAssertEqual(sanitized.scaleFactor, VirtualDisplayProfileRequest.maxScaleFactor)
        XCTAssertEqual(sanitized.refreshRate, VirtualDisplayProfileRequest.maxRefreshRate)
    }
    #endif
}
