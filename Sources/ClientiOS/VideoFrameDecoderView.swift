import AVFoundation
#if canImport(AVKit)
import AVKit
#endif
import Combine
import CoreMedia
import CoreVideo
import Diagnostics
import Foundation
import SharedModels
import SharedUtilities
import SwiftUI
import TransportWebRTC
import VideoToolbox
import os
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Video Frame Decoder

/// Decodes received `VideoFrameData` (H.264/HEVC) into `CVPixelBuffer` frames
/// using VideoToolbox's `VTDecompressionSession`.
///
/// Parameter sets (SPS/PPS) extracted on keyframes are used to create the
/// `CMVideoFormatDescription` needed to initialize the decoder.
final class VideoFrameDecoder: @unchecked Sendable {
    /// Hard ceiling on decoded frame dimensions. Comfortably above any real display
    /// (6K Pro Display XDR = 6016×3384, 8K = 7680×4320) while bounding the worst-case
    /// allocation a malformed or hostile keyframe's parameter sets can request.
    private static let maxDecodeDimension: Int32 = 8192
    /// FourCC `'av01'` (`kCMVideoCodecType_AV1`), safe on all deployment targets.
    private static let av1CodecType: CMVideoCodecType = 0x61763031

    /// Weak box passed as VideoToolbox's refcon so dropping `VideoFrameDecoder`
    /// without calling `stopDecoding()` never creates a permanent self-retain cycle.
    private final class CallbackBox {
        weak var decoder: VideoFrameDecoder?
        init(_ decoder: VideoFrameDecoder) {
            self.decoder = decoder
        }
    }

    private let lock = NSLock()
    private let decodeQueue = DispatchQueue(label: "com.mesutcy.remotedesktop.terminal.video-decode", qos: .userInitiated)
    private var decompressionSession: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var currentDynamicRange: StreamDynamicRange = .sdr
    private var callbackBoxRef: UnsafeMutableRawPointer?
    private var decodeGeneration: UInt64 = 0
    private var _decodedFrames: UInt64 = 0
    private var _decodeErrors: UInt64 = 0
    /// Reference-time of the last successful decode, used by the client watchdog to detect
    /// a stream that's receiving frames but never decoding (e.g. the initial keyframe's
    /// parameter sets were lost on the unreliable channel). Nil until the first success.
    private var _lastSuccessfulDecodeAt: TimeInterval?
    /// Reference-time the last frame was handed to the decoder. A screen that is not changing
    /// sends no frames at all, which is idle, not stalled.
    private var _lastFrameSubmittedAt: TimeInterval?
    /// Output-callback failures since the last successful decode. VideoToolbox can fail every
    /// frame of a session after a bad start (-8969, bad data) and a keyframe carrying the same
    /// parameter sets never rebuilt it, so only a manual "Retry video" recovered. Past this
    /// many, the next keyframe rebuilds the session, which is what that retry did.
    private var _callbackFailuresSinceSuccess = 0
    private static let callbackFailuresBeforeRebuild = 10
    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop.terminal", category: "VideoDecoder")
    private var hasLoggedDecodeStart = false
    private var hasLoggedDecodeSuccess = false

    var decodedFrames: UInt64 { lock.withLock { _decodedFrames } }
    var decodeErrors: UInt64 { lock.withLock { _decodeErrors } }

    /// Callback invoked on each decoded pixel buffer.
    var onDecodedFrame: ((CVPixelBuffer, CMTime) -> Void)?

    /// Invoked (debounced) when decoding fails on a non-keyframe — i.e. a delta
    /// arrived whose reference frame is missing (packet loss / mid-stream keyframe
    /// loss). The owner should ask the host for a fresh keyframe; otherwise the
    /// decoder emits errors indefinitely (the "(no keyframe)" stall).
    var onNeedsKeyframe: (() -> Void)?
    private var lastKeyframeRequest: TimeInterval = 0

    deinit {
        teardownSession()
    }

    /// Fire `onNeedsKeyframe` at most ~twice a second so a burst of failed deltas
    /// triggers a single recovery request rather than a flood.
    private func requestKeyframeRecovery() {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        let elapsed = now - lastKeyframeRequest
        if elapsed < 0.5 {
            lock.unlock()
            return
        }
        lastKeyframeRequest = now
        lock.unlock()
        onNeedsKeyframe?()
    }

    /// Client-side keyframe watchdog. Call periodically while frames are being received:
    /// if no frame has decoded successfully within `stallSeconds` (covers a lost initial
    /// keyframe whose parameter sets never arrived, where a non-keyframe decode failure may
    /// never occur), proactively request a fresh keyframe. Routed through the same debounced
    /// `requestKeyframeRecovery`, so it can't fire faster than that debounce (~2/sec).
    func requestKeyframeIfStalled(stallSeconds: TimeInterval = 2.0) {
        let now = Date().timeIntervalSinceReferenceDate
        let stalled = lock.withLock { () -> Bool in
            guard let submitted = _lastFrameSubmittedAt else {
                // No frame has ever been submitted yet — do not spam IDR requests while
                // waiting for the video channel to open or browsing App Stream apps.
                return false
            }
            guard let last = _lastSuccessfulDecodeAt else {
                // Frames have arrived but none has decoded successfully yet.
                return (now - submitted) >= stallSeconds || _decodeErrors > 0
            }
            // Stalled means frames keep arriving and none decodes. With nothing arriving
            // since the last good frame the Mac's screen is simply still; asking for a
            // keyframe then (every second, as this did) made the first frame after each
            // pause a full keyframe — a burst of bitrate and a soft picture exactly when
            // the user starts scrolling or typing again.
            guard submitted > last else { return false }
            return (now - last) >= stallSeconds
        }
        guard stalled else { return }
        requestKeyframeRecovery()
    }

    func stopDecoding() {
        lock.lock()
        decodeGeneration &+= 1
        lock.unlock()
        // Serialize VTDecompressionSessionWaitForAsynchronousFrames/Invalidate onto
        // `decodeQueue` so stopDecoding() neither stalls the main thread nor races
        // with an in-flight decode(frame) block. Subsequent decodeAsync() calls also
        // target `decodeQueue`, so teardown is guaranteed to complete strictly before
        // any frames from the next session decode.
        decodeQueue.async { [weak self] in
            self?.teardownSession()
        }
    }

    func decodeAsync(_ frame: VideoFrameData) {
        let generation = lock.withLock { () -> UInt64 in
            _lastFrameSubmittedAt = Date().timeIntervalSinceReferenceDate
            return decodeGeneration
        }
        decodeQueue.async { [weak self] in
            guard let self else { return }
            let isCurrent = self.lock.withLock { self.decodeGeneration == generation }
            guard isCurrent else { return }
            self.decode(frame)
        }
    }

    private func teardownSession() {
        let session: VTDecompressionSession?
        let boxRef: UnsafeMutableRawPointer?
        lock.lock()
        session = decompressionSession
        decompressionSession = nil
        formatDescription = nil
        currentDynamicRange = .sdr
        boxRef = callbackBoxRef
        callbackBoxRef = nil
        // Clear so the watchdog treats the next session as freshly started.
        _lastSuccessfulDecodeAt = nil
        _lastFrameSubmittedAt = nil
        _callbackFailuresSinceSuccess = 0
        lock.unlock()

        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        if let boxRef {
            Unmanaged<CallbackBox>.fromOpaque(boxRef).release()
        }
    }

    /// Status codes that indicate VideoToolbox invalidated or reclaimed the active
    /// hardware decompression context (common during iOS background/PiP transitions).
    /// Ignoring these leaves `decompressionSession` permanently unusable because the
    /// output callback never fires and unchanged SPS/PPS never triggers a rebuild.
    static func shouldResetSessionOnDecodeStatus(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr
    }

    /// Decode a received video frame. For keyframes with parameter sets,
    /// re-initializes the decoder if needed.
    func decode(_ frame: VideoFrameData) {
        lock.lock()
        let shouldLogDecodeStart = !hasLoggedDecodeStart
        if shouldLogDecodeStart {
            hasLoggedDecodeStart = true
        }
        lock.unlock()
        if shouldLogDecodeStart {
            logger.info(
                "Frame decode started: codec=\(frame.codec.rawValue), seq=\(frame.sequenceNumber), keyframe=\(frame.isKeyframe), bytes=\(frame.data.count)"
            )
        }

        // NOTE: the video data channel is intentionally unordered + unreliable
        // (isOrdered:false, maxRetransmits:0) for low latency, so frames legitimately
        // arrive out of order. We must NOT drop "non-contiguous" frames or request a
        // keyframe on every reorder — that caused a keyframe-request storm and made
        // the stream far worse. Recovery is handled purely by `requestKeyframeRecovery`
        // when VideoToolbox actually fails to decode (debounced), which is correct
        // regardless of ordering.

        // If this is a keyframe, (re-)initialize format description and session if needed.
        if frame.isKeyframe {
            let newFmt: CMVideoFormatDescription?
            switch frame.codec {
            case .av1:
                newFmt = createAV1FormatDescription(
                    parameterSets: frame.parameterSets,
                    width: frame.width,
                    height: frame.height
                )
            case .hevc:
                if let paramSets = frame.parameterSets, !paramSets.isEmpty {
                    newFmt = createFormatDescription(parameterSets: paramSets, codec: kCMVideoCodecType_HEVC)
                } else {
                    newFmt = nil
                }
            case .h264:
                if let paramSets = frame.parameterSets, !paramSets.isEmpty {
                    newFmt = createFormatDescription(parameterSets: paramSets, codec: kCMVideoCodecType_H264)
                } else {
                    newFmt = nil
                }
            }

            if let newFmt {
                let needsReset: Bool
                lock.lock()
                if let formatDescription {
                    needsReset = !CMFormatDescriptionEqual(formatDescription, otherFormatDescription: newFmt)
                        || currentDynamicRange != frame.dynamicRange
                        || _callbackFailuresSinceSuccess >= Self.callbackFailuresBeforeRebuild
                } else {
                    needsReset = true
                }
                if needsReset { _callbackFailuresSinceSuccess = 0 }
                lock.unlock()

                if needsReset {
                    resetSession(with: newFmt, dynamicRange: frame.dynamicRange)
                }
            }
        }

        lock.lock()
        guard let session = decompressionSession, let fmtDesc = formatDescription else {
            _decodeErrors += 1
            lock.unlock()
            // No decoder session yet. We can't start mid-GOP. This covers two cases:
            //   • a non-keyframe arrived first (normal), or
            //   • a frame *marked* keyframe arrived but with nil/empty parameter sets
            //     (a lost SPS/PPS fragment on the unreliable/unordered video channel).
            // In both cases we have no way to (re)init the decoder, so ask the host for a
            // fresh IDR (debounced) instead of silently waiting for one that never comes.
            requestKeyframeRecovery()
            return
        }
        lock.unlock()

        // Copy encoded bytes into block-buffer-owned memory.
        // Using borrowed Data memory is unsafe for asynchronous decode.
        let frameData = frame.data
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: frameData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: frameData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )

        guard blockStatus == noErr, let blockBuffer else {
            lock.lock()
            _decodeErrors += 1
            lock.unlock()
            logger.error("CMBlockBuffer creation failed: \(blockStatus)")
            return
        }

        let copyStatus = frameData.withUnsafeBytes { rawPtr in
            guard let baseAddress = rawPtr.baseAddress else {
                return kCMBlockBufferBadCustomBlockSourceErr
            }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: frameData.count
            )
        }

        guard copyStatus == kCMBlockBufferNoErr else {
            lock.lock()
            _decodeErrors += 1
            lock.unlock()
            logger.error("CMBlockBuffer copy failed: \(copyStatus)")
            return
        }

        // Create CMSampleBuffer
        var sampleBuffer: CMSampleBuffer?
        var sampleSize = frameData.count
        let pts = CMTime(seconds: frame.presentationTimestamp, preferredTimescale: 90000)
        var timingInfo = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)

        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: fmtDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )

        guard status == noErr, let sampleBuffer else {
            lock.lock()
            _decodeErrors += 1
            lock.unlock()
            logger.error("CMSampleBuffer creation failed: \(status)")
            return
        }

        // Decode
        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: nil,
            infoFlagsOut: &infoFlags
        )

        if decodeStatus != noErr {
            lock.lock()
            _decodeErrors += 1
            lock.unlock()
            if Self.shouldResetSessionOnDecodeStatus(decodeStatus) {
                logger.warning("Decoder session invalidated (\(decodeStatus)); tearing down for keyframe rebuild")
                teardownSession()
                requestKeyframeRecovery()
            } else {
                logger.error("Decode failed: \(decodeStatus)")
                // Request a fresh keyframe on both corrupt keyframes and orphaned deltas
                // (debounced by `requestKeyframeRecovery`).
                requestKeyframeRecovery()
            }
        }
    }

    // MARK: - Format Description

    /// Parse Annex-B parameter sets (start-code-delimited) into NAL units
    /// and create a CMVideoFormatDescription.
    private func createFormatDescription(parameterSets: Data, codec: CMVideoCodecType) -> CMVideoFormatDescription? {
        let nalUnits = parseAnnexBNALUnits(parameterSets)
        guard !nalUnits.isEmpty else { return nil }

        // Flatten all NAL units into one contiguous allocation so we can build
        // stable UnsafePointer values inside a single withUnsafeBufferPointer
        // scope that spans the CMVideoFormatDescription API call.
        // Storing baseAddress values *outside* a withUnsafeBufferPointer closure
        // is unsafe: Swift may move or release the backing store the moment the
        // closure exits, which is invisible in Debug builds but reliably crashes
        // (or silently corrupts) Release builds where the optimiser reuses memory.
        var flat: [UInt8] = []
        var offsets: [Int] = []
        var sizes: [Int] = []
        flat.reserveCapacity(nalUnits.reduce(0) { $0 + $1.count })
        for unit in nalUnits {
            offsets.append(flat.count)
            sizes.append(unit.count)
            flat.append(contentsOf: unit)
        }

        var fmt: CMVideoFormatDescription?
        flat.withUnsafeBufferPointer { flatBP in
            guard let base = flatBP.baseAddress else { return }
            // Build the pointer array inside this scope — all entries are
            // offsets into `flat`, which is pinned for the duration of the closure.
            let ptrs: [UnsafePointer<UInt8>] = offsets.map { base + $0 }
            let count = ptrs.count
            ptrs.withUnsafeBufferPointer { ptrsBP in
                sizes.withUnsafeBufferPointer { sizesBP in
                    guard let pp = ptrsBP.baseAddress,
                          let sp = sizesBP.baseAddress else { return }
                    let status: OSStatus
                    if codec == kCMVideoCodecType_H264 {
                        status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: count,
                            parameterSetPointers: pp,
                            parameterSetSizes: sp,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &fmt
                        )
                    } else {
                        if #available(iOS 16, macOS 13, *) {
                            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: count,
                                parameterSetPointers: pp,
                                parameterSetSizes: sp,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &fmt
                            )
                        } else {
                            status = -1
                        }
                    }
                    if status != noErr {
                        self.logger.warning("Format description creation failed: \(status)")
                    }
                }
            }
        }

        guard let createdFmt = fmt else { return nil }
        // Reject implausible dimensions from untrusted parameter sets before they
        // reach the decoder and pixel-buffer allocation.
        let dims = CMVideoFormatDescriptionGetDimensions(createdFmt)
        guard dims.width > 0, dims.height > 0,
              dims.width <= Self.maxDecodeDimension, dims.height <= Self.maxDecodeDimension else {
            logger.error("Rejecting stream: implausible video dimensions \(dims.width)×\(dims.height)")
            return nil
        }
        return createdFmt
    }

    /// Creates a `CMVideoFormatDescription` for AV1 (`av01`) video frames, attaching the
    /// `av1C` codec configuration box when supplied by the host.
    private func createAV1FormatDescription(
        parameterSets: Data?,
        width: Int,
        height: Int
    ) -> CMVideoFormatDescription? {
        guard width > 0, height > 0,
              width <= Int(Self.maxDecodeDimension),
              height <= Int(Self.maxDecodeDimension) else {
            logger.error("Rejecting AV1 stream: implausible video dimensions \(width)×\(height)")
            return nil
        }
        var extensions: [CFString: Any] = [:]
        if let parameterSets, !parameterSets.isEmpty {
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = [
                "av1C": parameterSets as CFData
            ]
        }
        var fmt: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: Self.av1CodecType,
            width: Int32(width),
            height: Int32(height),
            extensions: extensions.isEmpty ? nil : (extensions as CFDictionary),
            formatDescriptionOut: &fmt
        )
        if status != noErr {
            logger.warning("AV1 format description creation failed: \(status)")
            return nil
        }
        return fmt
    }

    /// Split Annex-B data into individual NAL units (removing 3- or 4-byte start codes).
    private func parseAnnexBNALUnits(_ data: Data) -> [Data] {
        var units: [Data] = []
        var i = data.startIndex
        let end = data.endIndex

        func findStartCode(from pos: Data.Index) -> (Data.Index, Int)? {
            var j = pos
            while j < end - 2 {
                if data[j] == 0 && data[j + 1] == 0 {
                    if j + 2 < end && data[j + 2] == 1 {
                        return (j, 3)
                    }
                    if j + 3 < end && data[j + 2] == 0 && data[j + 3] == 1 {
                        return (j, 4)
                    }
                }
                j += 1
            }
            return nil
        }

        // Find first start code
        guard let (firstStart, firstLen) = findStartCode(from: i) else { return [] }
        i = firstStart + firstLen

        while i < end {
            if let (nextStart, nextLen) = findStartCode(from: i) {
                units.append(data[i..<nextStart])
                i = nextStart + nextLen
            } else {
                units.append(data[i..<end])
                break
            }
        }

        return units
    }

    // MARK: - Session

    private func resetSession(
        with newFmt: CMVideoFormatDescription,
        dynamicRange: StreamDynamicRange
    ) {
        teardownSession()
        lock.lock()
        formatDescription = newFmt
        currentDynamicRange = dynamicRange
        lock.unlock()

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: dynamicRange == .hdr10
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]

        var session: VTDecompressionSession?
        let callbackBoxRef = Unmanaged.passRetained(CallbackBox(self)).toOpaque()
        let callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refcon, _, status, _, pixelBuffer, pts, _ in
                guard let refcon else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(refcon).takeUnretainedValue()
                guard let decoder = box.decoder else { return }
                guard status == noErr, let pixelBuffer else {
                    decoder.logger.error("Decode callback failed: \(status)")
                    decoder.lock.withLock {
                        decoder._decodeErrors += 1
                        decoder._callbackFailuresSinceSuccess += 1
                    }
                    decoder.requestKeyframeRecovery()
                    return
                }
                let dynamicRange = decoder.lock.withLock { decoder.currentDynamicRange }
                if dynamicRange == .hdr10 {
                    // Match the encoder's standards-correct HDR10 tagging:
                    // BT.2020 primaries + PQ transfer + BT.2020 matrix.
                    CVBufferSetAttachment(
                        pixelBuffer,
                        kCVImageBufferColorPrimariesKey,
                        kCVImageBufferColorPrimaries_ITU_R_2020,
                        .shouldPropagate
                    )
                    CVBufferSetAttachment(
                        pixelBuffer,
                        kCVImageBufferTransferFunctionKey,
                        kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                        .shouldPropagate
                    )
                    CVBufferSetAttachment(
                        pixelBuffer,
                        kCVImageBufferYCbCrMatrixKey,
                        kCVImageBufferYCbCrMatrix_ITU_R_2020,
                        .shouldPropagate
                    )
                } else {
                    // The decoder outputs SDR as BGRA. The format description is
                    // created from parameter sets without color extensions, so
                    // VideoToolbox may otherwise leave the decoded buffer without
                    // an explicit SDR color interpretation. Tag it as the same
                    // sRGB/BT.709 contract used by ScreenCaptureKit and the encoder;
                    // the sRGB transfer function preserves dark UI contrast.
                    CVBufferSetAttachment(
                        pixelBuffer,
                        kCVImageBufferColorPrimariesKey,
                        kCVImageBufferColorPrimaries_ITU_R_709_2,
                        .shouldPropagate
                    )
                    CVBufferSetAttachment(
                        pixelBuffer,
                        kCVImageBufferTransferFunctionKey,
                        kCVImageBufferTransferFunction_sRGB,
                        .shouldPropagate
                    )
                    CVBufferSetAttachment(
                        pixelBuffer,
                        kCVImageBufferYCbCrMatrixKey,
                        kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                        .shouldPropagate
                    )
                }
                decoder.lock.lock()
                decoder._decodedFrames += 1
                decoder._callbackFailuresSinceSuccess = 0
                decoder._lastSuccessfulDecodeAt = Date().timeIntervalSinceReferenceDate
                let shouldLogDecodeSuccess = !decoder.hasLoggedDecodeSuccess
                if shouldLogDecodeSuccess {
                    decoder.hasLoggedDecodeSuccess = true
                }
                decoder.lock.unlock()
                if shouldLogDecodeSuccess {
                    decoder.logger.info("Frame decode succeeded")
                }
                decoder.onDecodedFrame?(pixelBuffer, pts)
            },
            decompressionOutputRefCon: callbackBoxRef
        )

        var callbackRecord = callback
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFmt,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &session
        )

        if status == noErr, let session {
            lock.lock()
            decompressionSession = session
            self.callbackBoxRef = callbackBoxRef
            lock.unlock()
            logger.info("Decoder session created")
        } else {
            Unmanaged<CallbackBox>.fromOpaque(callbackBoxRef).release()
            // Forget the format so the next keyframe tries again. With it kept, every later
            // keyframe looked unchanged and a failed session was never rebuilt.
            lock.withLock { formatDescription = nil }
            logger.error("Decoder session creation failed: \(status)")
        }
    }

}

// MARK: - Video Renderer View Model

/// Receives decoded pixel buffers and provides them to the SwiftUI layer.
@MainActor
final class VideoRendererViewModel: ObservableObject {
    /// Most recent decoded frame for screenshots, thumbnails, and initial replay when a
    /// new display view mounts. Deliberately NOT `@Published`: display views subscribe to
    /// `framePublisher` directly so 60–120 fps frames never trigger SwiftUI body diffs.
    private(set) var latestPixelBuffer: CVPixelBuffer?
    @Published private(set) var hasDecodedFrame = false
    @Published private(set) var frameSize: DesktopSize?
    private(set) var framesDecoded: UInt64 = 0
    @Published private(set) var isReceiving = false
    @Published private(set) var codecName: String = "--"

    private(set) var lastDecodedAt: TimeInterval?

    /// Optional wire display filter for multi-display demultiplexing.
    var displayIDFilter: UInt8?

    /// Set by the owning screen to forward decode-failure keyframe requests to the
    /// session coordinator. Always delivered on the main actor.
    var onNeedsKeyframe: (() -> Void)?

    /// When true (for example, while the user tapped Pause inside Picture in Picture),
    /// decoded frames are held back from `framePublisher` so the picture freezes cleanly
    /// without tearing down the WebRTC session. Clearing this requests a fresh keyframe.
    var isPresentationPaused = false {
        didSet {
            guard oldValue != isPresentationPaused, !isPresentationPaused else { return }
            if let latest = latestPixelBuffer {
                framePublisher.send(latest)
            }
            onNeedsKeyframe?()
        }
    }

    /// Multicast of decoded frames on the main actor. Display views subscribe and
    /// enqueue each frame straight into their display layer — bypassing SwiftUI's
    /// `@Published` diffing, which coalesces and silently drops intermediate frames
    /// when the main thread is busy. Multiple views (preview card + fullscreen) can
    /// subscribe independently.
    let framePublisher = PassthroughSubject<CVPixelBuffer, Never>()

    /// Coalesces decoded frames arriving on VideoToolbox's callback thread into at most
    /// one scheduled main-thread drain at a time, eliminating per-frame `Task { @MainActor }` storms.
    private final class PendingFrameSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var pendingBuffer: CVPixelBuffer?
        private var pendingGeneration: UInt64 = 0
        private var scheduled = false

        func enqueue(_ buffer: CVPixelBuffer, generation: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            pendingBuffer = buffer
            pendingGeneration = generation
            if scheduled { return false }
            scheduled = true
            return true
        }

        func take() -> (CVPixelBuffer, UInt64)? {
            lock.lock()
            defer { lock.unlock() }
            scheduled = false
            guard let buffer = pendingBuffer else { return nil }
            pendingBuffer = nil
            return (buffer, pendingGeneration)
        }

        func clear() {
            lock.lock()
            pendingBuffer = nil
            scheduled = false
            lock.unlock()
        }
    }

    let decoder = VideoFrameDecoder()
    /// Optional latency tracker wired by the owning view/coordinator to capture wire/decode/present stats.
    weak var latencyTracker: FrameLatencyTracker?
    private let webRTCSessionManager: any WebRTCSessionManaging
    private let pendingFrameSlot = PendingFrameSlot()
    private var videoTask: Task<Void, Never>?
    /// Periodically asks the decoder to request a keyframe if the stream is receiving
    /// frames but not decoding any (lost initial keyframe). The decoder's own debounce
    /// rate-limits the actual request, so polling at ~1 Hz can't spam the host.
    private var decodeWatchdogTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop.terminal", category: "VideoRenderer")
    private var hasLoggedFirstRender = false
    private var receiveGeneration: UInt64 = 0
    /// Gate for late frames: a frame decoded just before stop must not set a stale
    /// buffer after teardown. True only between startReceiving and stopReceiving.
    private var acceptingFrames = false

    init(webRTCSessionManager: any WebRTCSessionManaging) {
        self.webRTCSessionManager = webRTCSessionManager
        decoder.onNeedsKeyframe = { [weak self] in
            Task { @MainActor [weak self] in
                self?.onNeedsKeyframe?()
            }
        }
    }

    func startReceiving() {
        videoTask?.cancel()
        videoTask = nil
        decodeWatchdogTask?.cancel()
        decodeWatchdogTask = nil
        receiveGeneration &+= 1
        let generation = receiveGeneration
        decoder.stopDecoding()
        pendingFrameSlot.clear()
        let slot = pendingFrameSlot
        decoder.onDecodedFrame = { [weak self] pixelBuffer, _ in
            guard slot.enqueue(pixelBuffer, generation: generation) else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let (latestBuffer, frameGen) = slot.take() else { return }
                    guard self.acceptingFrames, self.receiveGeneration == frameGen else { return }
                    // Direct fan-out of the latest coalesced decoded frame to subscribed views.
                    self.lastDecodedAt = ProcessInfo.processInfo.systemUptime
                    self.latestPixelBuffer = latestBuffer
                    self.framesDecoded = self.decoder.decodedFrames
                    if !self.isPresentationPaused {
                        self.framePublisher.send(latestBuffer)
                    }
                    if !self.hasDecodedFrame {
                        self.hasDecodedFrame = true
                    }
                    if !self.hasLoggedFirstRender {
                        self.hasLoggedFirstRender = true
                        self.logger.info("Renderer: first decoded frame presented to UI")
                    }
                }
            }
        }
        lastDecodedAt = nil
        latestPixelBuffer = nil
        hasDecodedFrame = false
        frameSize = nil
        framesDecoded = 0
        isReceiving = false
        codecName = "--"
        hasLoggedFirstRender = false
        acceptingFrames = true
        logger.info("Renderer: startReceiving gen=\(generation)")

        videoTask = Task { [weak self] in
            guard let self else { return }
            self.logger.info("Renderer: videoTask gen=\(generation) subscribed to receivedVideoFrames")
            for await frame in webRTCSessionManager.receivedVideoFrames() {
                guard !Task.isCancelled else { break }
                guard self.receiveGeneration == generation else {
                    self.logger.info("Renderer: videoTask gen=\(generation) superseded — exiting")
                    break
                }
                // Multi-display: when a filter is set, this renderer only decodes its own
                // display's frames (others share the channel). nil = accept all (single display).
                if let filter = self.displayIDFilter, frame.displayID != filter { continue }
                if !self.isReceiving {
                    self.isReceiving = true
                    self.logger.info("Renderer: first frame received gen=\(generation) \(frame.width)×\(frame.height) codec=\(frame.codec.rawValue) keyframe=\(frame.isKeyframe)")
                }
                let newSize = DesktopSize(width: Double(frame.width), height: Double(frame.height))
                if self.frameSize != newSize {
                    self.frameSize = newSize
                }
                let newCodec: String = switch frame.codec {
                case .hevc: "HEVC"
                case .h264: "H.264"
                case .av1: "AV1"
                }
                if self.codecName != newCodec {
                    self.codecName = newCodec
                }
                self.latencyTracker?.recordStage(.wire, sequenceNumber: frame.sequenceNumber, displayID: frame.displayID)
                self.decoder.decodeAsync(frame)
            }
            guard self.receiveGeneration == generation else { return }
            self.logger.info("Renderer: videoTask gen=\(generation) stream ended")
            self.isReceiving = false
        }

        // Client keyframe watchdog: while frames are arriving, nudge the host for an IDR
        // if nothing decodes within the stall window. Lost keyframe fragments on the
        // unreliable video channel otherwise leave the picture stuck with no decode error
        // to trigger the existing recovery path.
        decodeWatchdogTask?.cancel()
        decodeWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.receiveGeneration == generation else { return }
                // Nudge for an IDR whenever decoding is stalled — including before the very
                // first decoded frame. A secondary display that missed the host's initial
                // keyframe never sets `isReceiving`, so gating on it would deadlock it on
                // "waiting for frame"; `requestKeyframeIfStalled` already self-gates on the
                // stall window + recovery debounce.
                self.decoder.requestKeyframeIfStalled()
            }
        }
    }

    func stopReceiving() {
        videoTask?.cancel()
        videoTask = nil
        decodeWatchdogTask?.cancel()
        decodeWatchdogTask = nil
        receiveGeneration &+= 1
        acceptingFrames = false
        pendingFrameSlot.clear()
        decoder.stopDecoding()
        isReceiving = false
        lastDecodedAt = nil
        latestPixelBuffer = nil
        hasDecodedFrame = false
        frameSize = nil
        framesDecoded = 0
        codecName = "--"
        hasLoggedFirstRender = false
    }
}

// MARK: - Picture in Picture Policies (cross-platform, unit-tested)

enum PictureInPicturePreferences {
    static let autoStartKey = "client.pip.autoStartEnabled"

    static func isAutoStartEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: autoStartKey) == nil {
            return true
        }
        return defaults.bool(forKey: autoStartKey)
    }
}

enum PictureInPictureAutoStartPolicy {
    /// Automatic Picture in Picture from inline playback must never bypass App Lock
    /// or float a locked Mac screen over other apps.
    static func canAutoStart(
        userPreferenceEnabled: Bool,
        appLockEnabled: Bool,
        hostLocked: Bool,
        hasDecodedFrame: Bool
    ) -> Bool {
        userPreferenceEnabled && !appLockEnabled && !hostLocked && hasDecodedFrame
    }
}

enum PictureInPictureBackgroundPolicy {
    enum Action: Equatable, Sendable {
        /// Disconnect immediately on backgrounding (standard non-PiP behavior or mid-handshake).
        case disconnectImmediately
        /// Keep the live `.receiving` session running in the background (or no-op when already idle/error).
        case keepAlive
        /// Auto-PiP is armed: hold the session briefly so iOS can invoke `willStartPictureInPicture`,
        /// then disconnect if PiP did not engage.
        case graceWindow
    }

    static func actionOnEnterBackground(
        phase: ClientSessionCoordinator.SessionPhase,
        isPiPActive: Bool,
        isPiPStarting: Bool,
        canAutoStartPiP: Bool
    ) -> Action {
        switch phase {
        case .idle, .error:
            return .keepAlive
        case .connecting, .signalingConnected, .negotiating, .waitingForMedia:
            return .disconnectImmediately
        case .receiving:
            if isPiPActive || isPiPStarting {
                return .keepAlive
            }
            if canAutoStartPiP {
                return .graceWindow
            }
            return .disconnectImmediately
        }
    }

    static func shouldDisconnectOnPiPStop(
        isApplicationInBackground: Bool,
        phase: ClientSessionCoordinator.SessionPhase
    ) -> Bool {
        guard isApplicationInBackground else { return false }
        switch phase {
        case .idle, .error:
            return false
        case .connecting, .signalingConnected, .negotiating, .waitingForMedia, .receiving:
            return true
        }
    }
}

// MARK: - Shared HDR-capable display-layer presentation

/// Presentation helpers shared by the iOS (`VideoDisplayUIView`) and macOS
/// (`VideoDisplayNSView`) display views. Wraps a decoded pixel buffer in a sample
/// buffer and enqueues it into an `AVSampleBufferDisplayLayer` for zero-copy GPU
/// presentation, and opts the layer into EDR so HDR10 content actually shows in HDR.
enum VideoLayerPresenter {
    /// Attach a running host-clock `CMTimebase` so `AVSampleBufferDisplayLayer` and
    /// `AVPictureInPictureController` have a monotonic timeline for live frames.
    static func configureControlTimebase(for layer: AVSampleBufferDisplayLayer) {
        guard layer.controlTimebase == nil else { return }
        let clock = CMClockGetHostTimeClock()
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: clock,
            timebaseOut: &timebase
        ) == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(clock))
            CMTimebaseSetRate(timebase, rate: 1.0)
            layer.controlTimebase = timebase
        }
    }

    /// Keep EDR presentation synchronized with the decoded frame. The client can
    /// receive SDR when HDR was requested but the host cannot negotiate it (for
    /// example, while connecting to an older host), so enabling EDR once at view
    /// creation incorrectly tone-maps that SDR fallback and makes it look faded.
    /// iOS 17 / macOS 14+; older OSes stay on the system's SDR path.
    static func updateDynamicRange(for pixelBuffer: CVPixelBuffer?, on layer: AVSampleBufferDisplayLayer) {
        if #available(iOS 17.0, macOS 14.0, *) {
            let wantsEDR = pixelBuffer.map(isHDRPixelBuffer) ?? false
            if layer.wantsExtendedDynamicRangeContent != wantsEDR {
                layer.wantsExtendedDynamicRangeContent = wantsEDR
            }
        }
    }

    static func clear(_ layer: AVSampleBufferDisplayLayer) {
        updateDynamicRange(for: nil, on: layer)
        flushRemovingImage(layer)
    }

    /// Enqueue `pixelBuffer` for immediate display. Rebuilds `formatDescription` on a
    /// format/size change (it carries the HDR color attachments through to the sample
    /// buffer), checks `requiresFlushToResumeDecoding` on iOS 18+, and recovers a
    /// `.failed` layer (a plain `flush()` does not clear it).
    static func present(_ pixelBuffer: CVPixelBuffer,
                        in layer: AVSampleBufferDisplayLayer,
                        formatDescription: inout CMVideoFormatDescription?,
                        onNeedsKeyframe: (() -> Void)? = nil) {
        configureControlTimebase(for: layer)
        updateDynamicRange(for: pixelBuffer, on: layer)
        if status(of: layer) == .failed || requiresFlushToResume(layer) {
            flushRemovingImage(layer)
            formatDescription = nil
            onNeedsKeyframe?()
        }
        if formatDescription == nil ||
            !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: pixelBuffer) {
            var fmt: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmt)
            formatDescription = fmt
        }
        guard let formatDescription else { return }

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: now,
                                        decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr, let sampleBuffer else { return }

        // Present immediately — this is live video, not a timed playlist.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        enqueue(sampleBuffer, into: layer)
    }

    private static func isHDRPixelBuffer(_ pixelBuffer: CVPixelBuffer) -> Bool {
        guard let transferFunction = CVBufferCopyAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            nil
        ) else {
            return false
        }

        return CFEqual(transferFunction, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
            || CFEqual(transferFunction, kCVImageBufferTransferFunction_ITU_R_2100_HLG)
    }

    // iOS 18 / macOS 15 moved enqueue/flush/status onto `sampleBufferRenderer`. The
    // older calls must live in the `else` so Swift narrows availability and doesn't
    // warn about the symbols it deprecated in 18/15.
    private static func status(of layer: AVSampleBufferDisplayLayer) -> AVQueuedSampleBufferRenderingStatus {
        if #available(iOS 18.0, macOS 15.0, *) {
            return layer.sampleBufferRenderer.status
        } else {
            return layer.status
        }
    }
    private static func requiresFlushToResume(_ layer: AVSampleBufferDisplayLayer) -> Bool {
        if #available(iOS 18.0, macOS 15.0, *) {
            return layer.sampleBufferRenderer.requiresFlushToResumeDecoding
        } else {
            return false
        }
    }
    private static func enqueue(_ sb: CMSampleBuffer, into layer: AVSampleBufferDisplayLayer) {
        if #available(iOS 18.0, macOS 15.0, *) {
            layer.sampleBufferRenderer.enqueue(sb)
        } else {
            layer.enqueue(sb)
        }
    }
    private static func flushRemovingImage(_ layer: AVSampleBufferDisplayLayer) {
        if #available(iOS 18.0, macOS 15.0, *) {
            layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            layer.flushAndRemoveImage()
        }
    }
}

// MARK: - SwiftUI Video Renderer

#if canImport(UIKit) && !os(macOS)
/// Renders decoded video frames on iOS via a zero-copy `AVSampleBufferDisplayLayer`.
struct VideoFrameRendererView: UIViewRepresentable {
    let pixelBuffer: CVPixelBuffer?
    var displayMode: DisplayMappingEngine.DisplayMode = .fitDisplay
    /// When provided, the view subscribes to the renderer's frame publisher and
    /// enqueues every decoded frame directly (bypassing SwiftUI's `@Published`
    /// coalescing) for the smoothest playback. Defaults to nil → simple
    /// pixelBuffer-driven path.
    var renderer: VideoRendererViewModel? = nil
    /// Optional system Picture-in-Picture owner. It attaches to this view's
    /// sample-buffer layer, so PiP reuses the live decode/presentation path.
    var pictureInPicture: RemotePictureInPictureController? = nil
    /// Around the picture, where it doesn't fill the view.
    var letterbox: UIColor = .black

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> VideoDisplayUIView {
        let view = VideoDisplayUIView()
        view.backgroundColor = letterbox
        view.onNeedsKeyframe = { [weak renderer] in renderer?.onNeedsKeyframe?() }
        view.updateDisplayMode(displayMode)
        context.coordinator.pictureInPicture = pictureInPicture
        pictureInPicture?.attach(to: view)
        if let renderer {
            syncRendererSubscription(renderer, in: view, coordinator: context.coordinator)
        }
        return view
    }

    func updateUIView(_ uiView: VideoDisplayUIView, context: Context) {
        uiView.backgroundColor = letterbox
        uiView.onNeedsKeyframe = { [weak renderer] in renderer?.onNeedsKeyframe?() }
        if pictureInPicture?.isOwningLayer(uiView.displayLayer) != true {
            uiView.updateDisplayMode(displayMode)
        }
        context.coordinator.pictureInPicture = pictureInPicture
        pictureInPicture?.attach(to: uiView)
        // With a renderer wired, frames arrive via the publisher subscription; don't
        // also drive from the (coalesced) @Published value.
        if let renderer {
            syncRendererSubscription(renderer, in: uiView, coordinator: context.coordinator)
        } else {
            context.coordinator.cancellable?.cancel()
            context.coordinator.cancellable = nil
            context.coordinator.subscribedRendererID = nil
            uiView.display(pixelBuffer: pixelBuffer)
        }
    }

    private func syncRendererSubscription(_ renderer: VideoRendererViewModel, in view: VideoDisplayUIView, coordinator: Coordinator) {
        let id = ObjectIdentifier(renderer)
        guard coordinator.subscribedRendererID != id else { return }
        coordinator.cancellable?.cancel()
        coordinator.subscribedRendererID = id
        // Frames are published on the main actor; subscribe directly (no extra hop).
        coordinator.cancellable = renderer.framePublisher
            .sink { [weak view] buffer in view?.display(pixelBuffer: buffer) }
        // The publisher does not replay. Draw the latest decoded frame immediately so
        // switching focus between displays never waits for motion or an IDR.
        view.display(pixelBuffer: renderer.latestPixelBuffer)
    }

    static func dismantleUIView(_ uiView: VideoDisplayUIView, coordinator: Coordinator) {
        // If system PiP currently owns this layer (e.g. Duo fold/unfold, rotation, or
        // minimizing the fullscreen view to Home), hand the live view + subscription to
        // the PiP controller instead of cancelling and flushing it to black.
        if let pip = coordinator.pictureInPicture, pip.isOwningLayer(uiView.displayLayer) {
            pip.preserveActiveView(uiView, cancellable: coordinator.cancellable)
            coordinator.cancellable = nil
            coordinator.subscribedRendererID = nil
            return
        }
        coordinator.cancellable?.cancel()
        coordinator.cancellable = nil
        coordinator.subscribedRendererID = nil
        uiView.display(pixelBuffer: nil)
    }

    final class Coordinator {
        var cancellable: AnyCancellable?
        var subscribedRendererID: ObjectIdentifier?
        weak var pictureInPicture: RemotePictureInPictureController?
    }
}

/// UIView backed by `AVSampleBufferDisplayLayer` for zero-copy, HDR-capable GPU
/// presentation of decoded frames (no CIImage/CGImage readback).
final class VideoDisplayUIView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    fileprivate var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    private var formatDescription: CMVideoFormatDescription?
    private(set) var desiredDisplayMode: DisplayMappingEngine.DisplayMode = .fitDisplay
    var onNeedsKeyframe: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        VideoLayerPresenter.configureControlTimebase(for: displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func updateDisplayMode(_ mode: DisplayMappingEngine.DisplayMode) {
        desiredDisplayMode = mode
        let gravity: AVLayerVideoGravity = mode == .fillScreen ? .resizeAspectFill : .resizeAspect
        guard displayLayer.videoGravity != gravity else { return }
        displayLayer.videoGravity = gravity
    }

    func display(pixelBuffer: CVPixelBuffer?) {
        guard let pixelBuffer else {
            VideoLayerPresenter.clear(displayLayer)
            formatDescription = nil
            return
        }
        VideoLayerPresenter.present(
            pixelBuffer,
            in: displayLayer,
            formatDescription: &formatDescription,
            onNeedsKeyframe: onNeedsKeyframe
        )
    }
}

/// Owns the system Picture-in-Picture session for a live remote display or app window.
/// PiP is intentionally view-only: input continues only while the app is foreground
/// and PiP is inactive, and the system floating window receives no remote-control hooks.
@MainActor
final class RemotePictureInPictureController: NSObject, ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isStarting = false
    @Published private(set) var isPossible = false
    @Published private(set) var isPaused = false
    @Published var lastErrorMessage: String?

    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// True while auto-PiP from inline playback is both allowed by policy and supported.
    var canAutoStartNow: Bool {
        Self.isSupported && isPossible && autoStartAllowed
    }

    /// Invoked when the user taps Restore in the system PiP window so the app can
    /// bring the stream screen back to the foreground before AVKit animates back in.
    var onRestoreUserInterface: ((@escaping () -> Void) -> Void)?
    /// Invoked when the user taps Play/Pause in the system PiP window (`true` = paused).
    var onPauseStateChanged: ((Bool) -> Void)?
    /// Invoked after PiP finishes starting.
    var onDidStart: (() -> Void)?
    /// Invoked after PiP finishes stopping (either Restore or Close).
    var onDidStop: (() -> Void)?
    /// Invoked whenever AVKit changes the floating PiP render size.
    var onRenderSizeChanged: ((CMVideoDimensions) -> Void)?

    private weak var attachedView: VideoDisplayUIView?
    private weak var attachedLayer: AVSampleBufferDisplayLayer?
    /// If SwiftUI builds a replacement view while PiP owns an older dismantled view,
    /// remember it here and re-attach as soon as PiP stops.
    private weak var pendingView: VideoDisplayUIView?
    /// Keeps a dismantled view + its frame subscription alive while AVKit owns its layer.
    private var preservedView: VideoDisplayUIView?
    private var preservedCancellable: AnyCancellable?
    private var savedVideoGravity: AVLayerVideoGravity?

    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var autoStartAllowed = false
    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop.ios", category: "PictureInPicture")

    deinit {
        possibleObservation?.invalidate()
        controller?.delegate = nil
    }

    func attach(to view: VideoDisplayUIView) {
        let layer = view.displayLayer
        if isActive || isStarting || controller?.isPictureInPictureActive == true {
            if attachedLayer !== layer {
                pendingView = view
            }
            refreshPossibility()
            return
        }
        guard attachedLayer !== layer || controller == nil else {
            attachedView = view
            refreshPossibility()
            return
        }
        attachedView = view
        attachedLayer = layer
        pendingView = nil
        configureController(for: layer)
    }

    func attach(to layer: AVSampleBufferDisplayLayer) {
        if isActive || isStarting || controller?.isPictureInPictureActive == true {
            refreshPossibility()
            return
        }
        guard attachedLayer !== layer || controller == nil else {
            refreshPossibility()
            return
        }
        attachedView = nil
        attachedLayer = layer
        configureController(for: layer)
    }

    private func configureController(for layer: AVSampleBufferDisplayLayer) {
        VideoLayerPresenter.configureControlTimebase(for: layer)
        // Where Picture in Picture is unsupported the initializer returns nil through a
        // non-optional type, and touching the result crashed every session as it opened.
        guard Self.isSupported else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let next = AVPictureInPictureController(contentSource: source)
        next.delegate = self
        next.requiresLinearPlayback = true
        next.canStartPictureInPictureAutomaticallyFromInline = autoStartAllowed
        controller?.delegate = nil
        controller = next
        possibleObservation?.invalidate()
        possibleObservation = next.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshPossibility()
            }
        }
        refreshPossibility()
        syncAudioSessionPolicy()
    }

    func isOwningLayer(_ layer: AVSampleBufferDisplayLayer) -> Bool {
        (isActive || isStarting || controller?.isPictureInPictureActive == true) && attachedLayer === layer
    }

    func preserveActiveView(_ view: VideoDisplayUIView, cancellable: AnyCancellable?) {
        preservedView = view
        preservedCancellable = cancellable
    }

    func updateAutoStartEligibility(
        userPreferenceEnabled: Bool,
        appLockEnabled: Bool,
        hostLocked: Bool,
        hasDecodedFrame: Bool
    ) {
        let allowed = PictureInPictureAutoStartPolicy.canAutoStart(
            userPreferenceEnabled: userPreferenceEnabled,
            appLockEnabled: appLockEnabled,
            hostLocked: hostLocked,
            hasDecodedFrame: hasDecodedFrame
        )
        if autoStartAllowed != allowed {
            autoStartAllowed = allowed
            controller?.canStartPictureInPictureAutomaticallyFromInline = allowed
            syncAudioSessionPolicy()
        }
        if (hostLocked || appLockEnabled) && (isActive || isStarting) {
            stop()
        }
    }

    func toggle() {
        guard Self.isSupported else {
            lastErrorMessage = String(localized: "Picture in Picture isn’t supported on this device.")
            return
        }
        guard let controller else {
            lastErrorMessage = String(localized: "Video isn’t ready for Picture in Picture yet.")
            return
        }
        if controller.isPictureInPictureActive || isActive {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard Self.isSupported, let controller else { return }
        guard !controller.isPictureInPictureActive else { return }
        lastErrorMessage = nil
        _ = SessionAudioPolicy.shared.acquire(.pictureInPicture)
        controller.invalidatePlaybackState()
        guard controller.isPictureInPicturePossible else {
            logger.warning("PiP start skipped: isPictureInPicturePossible is false")
            lastErrorMessage = String(localized: "Picture in Picture isn’t ready yet. Wait for the stream to appear and try again.")
            syncAudioSessionPolicy()
            refreshPossibility()
            return
        }
        isStarting = true
        controller.startPictureInPicture()
        refreshPossibility()
    }

    func stop() {
        if let controller, controller.isPictureInPictureActive || isActive || isStarting {
            controller.stopPictureInPicture()
        }
        if !isActive && isStarting {
            isStarting = false
            syncAudioSessionPolicy()
        }
        refreshPossibility()
    }

    func detach() {
        stop()
        releasePreservedView()
        possibleObservation?.invalidate()
        possibleObservation = nil
        controller?.delegate = nil
        controller = nil
        attachedView = nil
        attachedLayer = nil
        pendingView = nil
        isActive = false
        isStarting = false
        isPossible = false
        if isPaused {
            isPaused = false
            onPauseStateChanged?(false)
        }
        autoStartAllowed = false
        SessionAudioPolicy.shared.release(.pictureInPicture)
    }

    func notifyPlaybackStateChanged() {
        controller?.invalidatePlaybackState()
    }

    private func syncAudioSessionPolicy() {
        if isActive || isStarting || (autoStartAllowed && controller != nil) {
            _ = SessionAudioPolicy.shared.acquire(.pictureInPicture)
        } else {
            SessionAudioPolicy.shared.release(.pictureInPicture)
        }
    }

    private func releasePreservedView() {
        preservedCancellable?.cancel()
        preservedCancellable = nil
        if let preservedView {
            preservedView.display(pixelBuffer: nil)
            self.preservedView = nil
        }
    }

    private func restoreVideoGravityIfNeeded() {
        if let saved = savedVideoGravity {
            attachedLayer?.videoGravity = saved
            savedVideoGravity = nil
        } else if let view = attachedView {
            view.updateDisplayMode(view.desiredDisplayMode)
        }
    }

    private func refreshPossibility() {
        isPossible = Self.isSupported && (controller?.isPictureInPicturePossible ?? false)
    }
}

extension RemotePictureInPictureController: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        logger.info("PiP will start")
        isStarting = true
        isActive = true
        lastErrorMessage = nil
        _ = SessionAudioPolicy.shared.acquire(.pictureInPicture)
        if let layer = attachedLayer {
            savedVideoGravity = layer.videoGravity
            // Always show the entire Mac screen uncropped inside the small floating PiP window.
            layer.videoGravity = .resizeAspect
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        logger.info("PiP did start")
        isStarting = false
        isActive = true
        pictureInPictureController.invalidatePlaybackState()
        refreshPossibility()
        onDidStart?()
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        logger.info("PiP will stop")
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        logger.info("PiP did stop")
        isStarting = false
        isActive = false
        if isPaused {
            isPaused = false
            onPauseStateChanged?(false)
        }
        restoreVideoGravityIfNeeded()
        releasePreservedView()
        if let nextView = pendingView {
            pendingView = nil
            attachedView = nextView
            attachedLayer = nextView.displayLayer
            configureController(for: nextView.displayLayer)
        }
        syncAudioSessionPolicy()
        refreshPossibility()
        onDidStop?()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        logger.error("PiP failed to start: \(error.localizedDescription, privacy: .public)")
        isStarting = false
        isActive = false
        restoreVideoGravityIfNeeded()
        releasePreservedView()
        lastErrorMessage = String(localized: "Couldn’t start Picture in Picture.")
        syncAudioSessionPolicy()
        refreshPossibility()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        if let onRestoreUserInterface {
            onRestoreUserInterface {
                completionHandler(true)
            }
        } else {
            completionHandler(true)
        }
    }
}

extension RemotePictureInPictureController: @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        let paused = !playing
        guard isPaused != paused else { return }
        isPaused = paused
        onPauseStateChanged?(paused)
        pictureInPictureController.invalidatePlaybackState()
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool { isPaused }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        onRenderSizeChanged?(newRenderSize)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion: @escaping () -> Void
    ) { completion() }
}
#endif

#if os(macOS)
/// macOS counterpart using NSViewRepresentable.
struct VideoFrameRendererViewMac: NSViewRepresentable {
    let pixelBuffer: CVPixelBuffer?
    var renderer: VideoRendererViewModel? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> VideoDisplayNSView {
        let view = VideoDisplayNSView()
        if let renderer {
            syncRendererSubscription(renderer, in: view, coordinator: context.coordinator)
        }
        return view
    }

    func updateNSView(_ nsView: VideoDisplayNSView, context: Context) {
        if let renderer {
            syncRendererSubscription(renderer, in: nsView, coordinator: context.coordinator)
        } else {
            context.coordinator.cancellable?.cancel()
            context.coordinator.cancellable = nil
            context.coordinator.subscribedRendererID = nil
            nsView.display(pixelBuffer: pixelBuffer)
        }
    }

    private func syncRendererSubscription(_ renderer: VideoRendererViewModel, in view: VideoDisplayNSView, coordinator: Coordinator) {
        let id = ObjectIdentifier(renderer)
        guard coordinator.subscribedRendererID != id else { return }
        coordinator.cancellable?.cancel()
        coordinator.subscribedRendererID = id
        coordinator.cancellable = renderer.framePublisher
            .sink { [weak view] buffer in view?.display(pixelBuffer: buffer) }
        view.display(pixelBuffer: renderer.latestPixelBuffer)
    }

    static func dismantleNSView(_ nsView: VideoDisplayNSView, coordinator: Coordinator) {
        coordinator.cancellable?.cancel()
        coordinator.cancellable = nil
        coordinator.subscribedRendererID = nil
        nsView.display(pixelBuffer: nil)
    }

    final class Coordinator {
        var cancellable: AnyCancellable?
        var subscribedRendererID: ObjectIdentifier?
    }
}

/// NSView whose backing layer is an `AVSampleBufferDisplayLayer` — zero-copy,
/// HDR-capable presentation. (Replaces a per-frame `CIImage → createCGImage`
/// GPU→CPU readback that could never display HDR and was the heaviest path.)
final class VideoDisplayNSView: NSView {
    private var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    private var formatDescription: CMVideoFormatDescription?

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        VideoLayerPresenter.configureControlTimebase(for: displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer { AVSampleBufferDisplayLayer() }

    func display(pixelBuffer: CVPixelBuffer?) {
        guard let pixelBuffer else {
            VideoLayerPresenter.clear(displayLayer)
            formatDescription = nil
            return
        }
        VideoLayerPresenter.present(pixelBuffer, in: displayLayer, formatDescription: &formatDescription)
    }
}
#endif

// MARK: - Multi-display demux (Tier 4a, client)

/// Drives the additional displays the host streams in parallel. Wire 0 stays permanently on
/// the screen's `primary` renderer; each secondary (wire ID 1, 2, 3) keeps its own persistent
/// `VideoRendererViewModel` so every display decodes continuously and focus swaps never tear
/// down a running decoder or feed cross-display delta frames into the wrong VTDecompressionSession.
@MainActor
final class MultiDisplayRenderer: ObservableObject {
    /// Host caps secondary streams to 3 (+1 primary = 4 total).
    static let maxStreamedDisplays = 4

    /// The non-focused displays, shown as thumbnails.
    @Published private(set) var secondaryWireIDs: [UInt8] = []
    /// The wire ID currently presented on the main surface.
    @Published private(set) var focusedWireID: UInt8 = 0
    /// Human-readable display labels keyed by wire ID.
    @Published private(set) var displayLabels: [UInt8: String] = [:]

    private var activeWireIDs: [UInt8] = [0]
    private var renderers: [UInt8: VideoRendererViewModel] = [:]
    private let webRTCSessionManager: any WebRTCSessionManaging
    private weak var primary: VideoRendererViewModel?
    /// Lets a secondary renderer ask the host for a fresh keyframe.
    var onNeedsKeyframe: (() -> Void)?

    init(webRTCSessionManager: any WebRTCSessionManaging, primary: VideoRendererViewModel) {
        self.webRTCSessionManager = webRTCSessionManager
        self.primary = primary
    }

    /// Renderer for the display currently focused on the main surface.
    var focusedRenderer: VideoRendererViewModel? {
        focusedWireID == 0 ? primary : (renderers[focusedWireID] ?? primary)
    }

    func renderer(for wireID: UInt8) -> VideoRendererViewModel? {
        wireID == 0 ? primary : renderers[wireID]
    }

    func label(for wireID: UInt8) -> String {
        displayLabels[wireID] ?? "Display \(Int(wireID) + 1)"
    }

    /// `count` = total streamed displays incl. the primary (wire IDs 0..<count, capped to 4).
    /// 1 (or 0) restores single-display (primary decodes everything).
    func setActive(count: Int, labels: [UInt8: String] = [:]) {
        let capped = min(max(count, 1), Self.maxStreamedDisplays)
        activeWireIDs = capped > 1 ? (0..<capped).map { UInt8($0) } : [0]
        displayLabels = labels
        if !activeWireIDs.contains(focusedWireID) { focusedWireID = 0 }
        reconfigure()
    }

    /// Move the main surface to `wireID` instantaneously without restarting any decoder.
    func focus(_ wireID: UInt8) {
        guard activeWireIDs.contains(wireID), wireID != focusedWireID else { return }
        focusedWireID = wireID
        secondaryWireIDs = activeWireIDs.filter { $0 != focusedWireID }
        if focusedRenderer?.hasDecodedFrame != true {
            onNeedsKeyframe?()
        }
    }

    private func reconfigure() {
        let multi = activeWireIDs.count > 1
        // Keep wire 0 permanently bound to `primary` so switching focus never swaps the
        // frame stream entering an existing VideoToolbox decompression session.
        primary?.displayIDFilter = multi ? 0 : nil
        let neededSecondaryWires = Set(activeWireIDs.filter { $0 != 0 })
        for (id, vm) in renderers where !neededSecondaryWires.contains(id) {
            vm.stopReceiving()
            renderers[id] = nil
        }
        var createdAny = false
        for id in neededSecondaryWires.sorted() where renderers[id] == nil {
            let vm = VideoRendererViewModel(webRTCSessionManager: webRTCSessionManager)
            vm.displayIDFilter = id
            vm.onNeedsKeyframe = { [weak self] in self?.onNeedsKeyframe?() }
            vm.startReceiving()
            renderers[id] = vm
            createdAny = true
        }
        secondaryWireIDs = activeWireIDs.filter { $0 != focusedWireID }
        // Only nudge a keyframe when a brand-new secondary decoder was spawned.
        if createdAny { onNeedsKeyframe?() }
    }

    func stopAll() {
        renderers.values.forEach { $0.stopReceiving() }
        renderers.removeAll()
        secondaryWireIDs = []
        displayLabels = [:]
        activeWireIDs = [0]
        focusedWireID = 0
        primary?.displayIDFilter = nil
    }
}

/// One secondary display's live thumbnail surface (zero-copy, reuses the platform video view).
struct DisplayThumbnailView: View {
    @ObservedObject var renderer: VideoRendererViewModel

    var body: some View {
        ZStack {
            #if canImport(UIKit) && !os(macOS)
            VideoFrameRendererView(pixelBuffer: renderer.latestPixelBuffer, renderer: renderer)
            #elseif os(macOS)
            VideoFrameRendererViewMac(pixelBuffer: renderer.latestPixelBuffer, renderer: renderer)
            #endif
            // No frames yet → this display isn't arriving (host not streaming it, e.g. an older
            // host without multi-display support, or it's still starting). Show that rather than
            // a confusing black box.
            if !renderer.hasDecodedFrame {
                VStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text("waiting for display…")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
        }
    }
}

/// Horizontal strip of live thumbnails for every additional streamed display. Tapping one
/// invokes `onFocus(wireID)` so the screen can promote it (e.g. via a display switch).
struct MultiDisplayThumbnailStrip: View {
    @ObservedObject var multi: MultiDisplayRenderer
    var onFocus: ((UInt8) -> Void)? = nil

    var body: some View {
        if !multi.secondaryWireIDs.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(multi.secondaryWireIDs, id: \.self) { wireID in
                        if let vm = multi.renderer(for: wireID) {
                            let displayLabel = multi.label(for: wireID)
                            DisplayThumbnailView(renderer: vm)
                                .frame(width: 168, height: 104)
                                .background(Color.black)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(alignment: .bottomLeading) {
                                    Text(displayLabel)
                                        .font(.system(size: 10, weight: .medium))
                                        .lineLimit(1)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(.black.opacity(0.65), in: Capsule())
                                        .padding(6)
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.25))
                                )
                                .accessibilityLabel("Switch to \(displayLabel)")
                                .onTapGesture { onFocus?(wireID) }
                        }
                    }
                }
                .padding(10)
            }
            .background(.black.opacity(0.35))
        }
    }
}

#if SCREENSHOTS && canImport(UIKit)
extension VideoRendererViewModel {
    /// Screenshot builds only: show a fictional desktop as if it were the stream, so store
    /// images of a session never carry a real screen.
    func showSample(_ image: UIImage) {
        guard let cg = image.cgImage else { return }
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                     kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, cg.width, cg.height, kCVPixelFormatType_32BGRA, attrs, &buffer) == kCVReturnSuccess,
              let buffer else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: cg.width, height: cg.height,
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        latestPixelBuffer = buffer
        hasDecodedFrame = true
        frameSize = DesktopSize(width: Double(cg.width), height: Double(cg.height))
        // A stream sends frames continuously; a display view made later (a fold, a new layout)
        // waits for the next one. Keep resending the sample so every view gets a picture.
        Task { @MainActor [weak self] in
            while let self, self.latestPixelBuffer === buffer {
                self.framePublisher.send(buffer)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}
#endif
