#if os(macOS)
import CoreMedia
import Foundation
import os
import SharedModels
import VideoToolbox

/// Hardware-accelerated H.264/HEVC encoder backed by VideoToolbox.
///
/// Conforms to ``EncoderPipelineProtocol`` so it can be wired into the host
/// streaming pipeline. Also exposes ``encodeSampleBuffer(_:)`` for direct
/// use by ``EncoderCaptureFrameBridge``.
public final class VideoToolboxEncoder: EncoderPipelineProtocol, @unchecked Sendable {

    // MARK: - Public State

    private var _encoderState: EncoderState = .idle
    private var _encoderDiagnostics = EncoderDiagnostics()
    public var encoderState: EncoderState { lock.withLock { _encoderState } }
    public var encoderDiagnostics: EncoderDiagnostics { lock.withLock { _encoderDiagnostics } }
    public var isEncoding: Bool { encoderState == .encoding }

    // MARK: - Private

    private var session: VTCompressionSession?
    private var configuration: EncoderConfiguration?
    private var sessionGeneration: UInt64 = 0
    private var textSharpnessEnabled = false
    private var consecutiveSessionRebuilds = 0
    private static let maxConsecutiveSessionRebuilds = 3
    private weak var frameReceiver: (any EncodedFrameReceiver)?

    private var sequenceNumber: UInt64 = 0
    /// Last bitrate the adaptive controller requested via `setBitrate`. Reset in
    /// `stopEncoding()` and at the start of `configure(...)` so a lowered rate from
    /// an earlier session or preset never ratchets into a brand-new session.
    private var lastRequestedBitrate: Int?
    private var bitrateGeneration: UInt64 = 0
    private let rebuildQueue = DispatchQueue(label: "com.remotedesktop.host.videotoolbox.rebuild")
    private var shouldForceNextFrameKeyframe = false
    /// `true` only when the active compression session accepted the LTR
    /// properties (hardware HEVC). Gates the LTR frame options and token tracking.
    private var ltrEnabled = false
    /// Set by ``invalidateReferenceFrames()`` on an LTR session: the next frame
    /// additionally carries `kVTEncodeFrameOptionKey_ForceLTRRefresh`.
    private var shouldForceLTRRefresh = false
    /// LTR acknowledgement tokens emitted on the output callback that the client
    /// has not confirmed, plus tokens the client has confirmed (via
    /// ``acknowledgeLongTermReference(token:)``). Both are bounded.
    private var pendingLTRTokens: [Int] = []
    private var acknowledgedLTRTokens: [Int] = []
    private static let maxTrackedLTRTokens = 4
    /// Consecutive encode failures; a short run forces a keyframe to re-sync.
    private var consecutiveEncodeErrors = 0
    private var stateContinuations: [UUID: AsyncStream<EncoderState>.Continuation] = [:]
    private let lock = NSLock()
    private let logger = Logger(subsystem: "com.remotedesktop.host", category: "VideoToolboxEncoder")

    public init() {}

    deinit {
        if let existing = lock.withLock({ () -> VTCompressionSession? in
            let current = session
            session = nil
            return current
        }) {
            VTCompressionSessionInvalidate(existing)
        }
    }

    // MARK: - EncoderPipelineProtocol

    public func configure(for display: DisplayDescriptor, qualityPreset: StreamQualityPreset, codec: EncodedFrameCodec) async throws {
        try await configure(
            for: display,
            qualityPreset: qualityPreset,
            codec: codec,
            dynamicRange: .sdr
        )
    }

    public func configure(
        for display: DisplayDescriptor,
        qualityPreset: StreamQualityPreset,
        codec: EncodedFrameCodec,
        dynamicRange: StreamDynamicRange
    ) async throws {
        try await configure(
            for: display,
            qualityPreset: qualityPreset,
            codec: codec,
            dynamicRange: dynamicRange,
            minLongEdge: 0
        )
    }

    public func configure(
        for display: DisplayDescriptor,
        qualityPreset: StreamQualityPreset,
        codec: EncodedFrameCodec,
        dynamicRange: StreamDynamicRange,
        minLongEdge: Int
    ) async throws {
        // Every new session/preset starts fresh so a congestion cut from a previous
        // session cannot ratchet the new session down before it begins.
        let useTextSharpness = lock.withLock { () -> Bool in
            lastRequestedBitrate = nil
            bitrateGeneration &+= 1
            consecutiveSessionRebuilds = 0
            return textSharpnessEnabled && VideoEncoderCapabilities.supportsHardwareHEVC444Encode
        }

        func config(for codecChoice: EncodedFrameCodec) -> EncoderConfiguration {
            let effectiveRange: StreamDynamicRange = (codecChoice == .h264) ? .sdr : dynamicRange
            let enable444 = codecChoice == .hevc && effectiveRange == .sdr && useTextSharpness
            return EncoderConfiguration.forPreset(
                qualityPreset,
                codec: codecChoice,
                width: Int(display.pixelSize.width),
                height: Int(display.pixelSize.height),
                dynamicRange: effectiveRange,
                minLongEdge: minLongEdge,
                textSharpness: enable444
            )
        }

        var cfg = config(for: codec)
        do {
            try buildSession(configuration: cfg)
        } catch {
            // If the requested codec's session can't be created on this machine
            // (e.g. no hardware AV1/HEVC encoder or HEVC 4:4:4 profile), fall back
            // gracefully so the session still starts rather than failing entirely.
            guard codec == .hevc || codec == .av1 else {
                transition(to: .failed)
                throw error
            }
            let fallbackCodec: EncodedFrameCodec = (codec == .av1 && VideoEncoderCapabilities.supportsHardwareHEVCEncode) ? .hevc : .h264
            logger.warning("\(codec.rawValue.uppercased(), privacy: .public) encoder unavailable (\(error.localizedDescription, privacy: .public)); falling back to \(fallbackCodec.rawValue.uppercased(), privacy: .public)")
            cfg = config(for: fallbackCodec)
            do {
                try buildSession(configuration: cfg)
            } catch {
                if fallbackCodec == .hevc {
                    logger.warning("HEVC fallback also unavailable (\(error.localizedDescription, privacy: .public)); falling back to H.264")
                    cfg = config(for: .h264)
                    do {
                        try buildSession(configuration: cfg)
                    } catch {
                        transition(to: .failed)
                        throw error
                    }
                } else {
                    transition(to: .failed)
                    throw error
                }
            }
        }

        lock.withLock {
            _encoderDiagnostics.configuredCodec = cfg.codec
            _encoderDiagnostics.configuredWidth = cfg.width
            _encoderDiagnostics.configuredHeight = cfg.height
            _encoderDiagnostics.configuredBitrate = cfg.averageBitrate
            _encoderDiagnostics.reconfigureCount += 1
        }
        transition(to: .configured)
        logger.info("Configured \(cfg.summaryDescription, privacy: .public)")
    }

    public func reconfigure(for display: DisplayDescriptor, qualityPreset: StreamQualityPreset, codec: EncodedFrameCodec) async throws {
        try await reconfigure(
            for: display,
            qualityPreset: qualityPreset,
            codec: codec,
            dynamicRange: .sdr
        )
    }

    public func reconfigure(
        for display: DisplayDescriptor,
        qualityPreset: StreamQualityPreset,
        codec: EncodedFrameCodec,
        dynamicRange: StreamDynamicRange
    ) async throws {
        await stopEncoding()
        try await configure(
            for: display,
            qualityPreset: qualityPreset,
            codec: codec,
            dynamicRange: dynamicRange,
            minLongEdge: 0
        )
    }

    public func reconfigure(
        for display: DisplayDescriptor,
        qualityPreset: StreamQualityPreset,
        codec: EncodedFrameCodec,
        dynamicRange: StreamDynamicRange,
        minLongEdge: Int
    ) async throws {
        await stopEncoding()
        try await configure(
            for: display,
            qualityPreset: qualityPreset,
            codec: codec,
            dynamicRange: dynamicRange,
            minLongEdge: minLongEdge
        )
    }

    public func startEncoding() async throws {
        guard encoderState == .configured else {
            throw EncoderError.notConfigured
        }
        lock.withLock {
            sequenceNumber = 0
            shouldForceNextFrameKeyframe = true
        }
        transition(to: .encoding)
        logger.info("Encoding started")
    }

    public func flush() async throws {
        let session = lock.withLock { self.session }
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    public func stopEncoding() async {
        // Take the session out under the lock before invalidating, advance generation
        // so late flushed callbacks cannot emit stale frames, and reset bitrate ratchet.
        let s = lock.withLock { () -> VTCompressionSession? in
            let current = self.session
            self.session = nil
            self.sessionGeneration &+= 1
            self.lastRequestedBitrate = nil
            self.consecutiveSessionRebuilds = 0
            self.ltrEnabled = false
            self.shouldForceLTRRefresh = false
            self.pendingLTRTokens.removeAll(keepingCapacity: true)
            self.acknowledgedLTRTokens.removeAll(keepingCapacity: true)
            return current
        }
        if let s {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
        transition(to: .idle)
        logger.info("Encoding stopped")
    }

    public func setEncodedFrameReceiver(_ receiver: (any EncodedFrameReceiver)?) {
        lock.withLock { frameReceiver = receiver }
    }

    public func forceKeyframe() {
        lock.withLock {
            shouldForceNextFrameKeyframe = true
            shouldForceLTRRefresh = false
            // A forced IDR starts a fresh reference chain; tokens from the old
            // chain can no longer be used as long-term references.
            pendingLTRTokens.removeAll(keepingCapacity: true)
            acknowledgedLTRTokens.removeAll(keepingCapacity: true)
        }
    }

    /// Loss-feedback recovery for the LTR path: force an IDR *and* tell the
    /// encoder to abandon every long-term reference (clearing acknowledged and
    /// unacknowledged tokens) so no later P frame can reference a picture the
    /// client reported losing. With no acknowledged token left the encoder's
    /// LTR refresh encodes an IDR — the safe fallback.
    public func invalidateReferenceFrames() {
        lock.withLock {
            shouldForceNextFrameKeyframe = true
            if ltrEnabled {
                shouldForceLTRRefresh = true
                _encoderDiagnostics.ltrReferenceInvalidations += 1
            } else {
                shouldForceLTRRefresh = false
            }
            pendingLTRTokens.removeAll(keepingCapacity: true)
            acknowledgedLTRTokens.removeAll(keepingCapacity: true)
        }
    }

    /// Client confirmed delivery of an LTR frame; allow the encoder to use it as
    /// a long-term reference. Ignored when LTR is not active. Callers must not
    /// acknowledge a token from a frame the client failed to decode — use
    /// ``invalidateReferenceFrames()`` instead.
    public func acknowledgeLongTermReference(token: Int) {
        lock.withLock {
            guard ltrEnabled else { return }
            pendingLTRTokens.removeAll { $0 == token }
            guard !acknowledgedLTRTokens.contains(token) else { return }
            acknowledgedLTRTokens.append(token)
            if acknowledgedLTRTokens.count > Self.maxTrackedLTRTokens {
                acknowledgedLTRTokens.removeFirst(acknowledgedLTRTokens.count - Self.maxTrackedLTRTokens)
            }
        }
    }

    public func setTextSharpness(_ enabled: Bool) {
        lock.withLock { textSharpnessEnabled = enabled }
    }

    public func updateExpectedFrameRate(_ fps: Int) {
        let clampedFPS = max(1, fps)
        let snapshot = lock.withLock { () -> (VTCompressionSession?, EncoderConfiguration?) in
            configuration?.expectedFrameRate = clampedFPS
            return (session, configuration)
        }
        guard let session = snapshot.0 else { return }
        setSessionProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                           value: NSNumber(value: clampedFPS), label: "ExpectedFrameRate")
        if let cfg = snapshot.1 {
            let maxDuration = Double(max(1, cfg.maxKeyframeInterval)) / Double(clampedFPS)
            setSessionProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                               value: NSNumber(value: maxDuration), label: "MaxKeyFrameIntervalDuration")
        }
    }

    public func setBitrate(_ bps: Int) {
        guard bps > 0 else { return }
        // Remember the requested bitrate even when the session is momentarily nil
        // (mid-reconfigure) so buildSession can re-apply it; otherwise the new session
        // would start at the preset's full bitrate and diverge from the controller.
        let (session, capturedGeneration) = lock.withLock { () -> (VTCompressionSession?, UInt64) in
            lastRequestedBitrate = bps
            bitrateGeneration &+= 1
            return (self.session, self.bitrateGeneration)
        }
        guard let session else { return }
        // VideoToolbox accepts dynamic AverageBitRate updates without
        // tearing down the session.  We mirror it into diagnostics so
        // the stats overlay reflects what's actually being encoded.
        setSessionProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                           value: NSNumber(value: bps), label: "AverageBitRate")
        lock.withLock {
            guard self.bitrateGeneration == capturedGeneration else { return }
            _encoderDiagnostics.configuredBitrate = bps
        }
    }

    public func stateChanges() -> AsyncStream<EncoderState> {
        AsyncStream { [weak self] continuation in
            guard let self else { continuation.finish(); return }
            let id = UUID()
            let current = self.lock.withLock { () -> EncoderState in
                self.stateContinuations[id] = continuation
                return self._encoderState
            }
            // Emit the current state immediately so a new subscriber doesn't sit on stale UI until
            // the next transition (matches ScreenCaptureEngine.stateChanges()).
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                _ = self?.lock.withLock { self?.stateContinuations.removeValue(forKey: id) }
            }
        }
    }

    // MARK: - Direct Encode (used by EncoderCaptureFrameBridge)

    public func encodeSampleBuffer(_ sampleBuffer: CMSampleBuffer) throws {
        // Atomically snapshot state, session, generation, and configuration so this
        // background encode call can't race a MainActor stopEncoding/buildSession or
        // tag stale flushed frames with a newer session's metadata.
        let snapshot = lock.withLock { () -> (VTCompressionSession, EncoderConfiguration, UInt64, Bool, Bool, [Int])? in
            guard _encoderState == .encoding,
                  let session = self.session,
                  let cfg = self.configuration else { return nil }
            let forceKF = shouldForceNextFrameKeyframe
            if forceKF { shouldForceNextFrameKeyframe = false }
            let forceLTRRefresh = ltrEnabled && shouldForceLTRRefresh
            shouldForceLTRRefresh = false
            let acknowledged = ltrEnabled ? acknowledgedLTRTokens : []
            return (session, cfg, sessionGeneration, forceKF, forceLTRRefresh, acknowledged)
        }
        guard let (session, configSnapshot, generationSnapshot, forceKeyframe, forceLTRRefresh, acknowledgedLTRTokens) = snapshot else {
            throw EncoderError.notEncoding
        }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            throw EncoderError.noImageBuffer
        }
        var frameOptions: [String: Any] = [:]
        if forceKeyframe {
            frameOptions[kVTEncodeFrameOptionKey_ForceKeyFrame as String] = true
        }
        if forceLTRRefresh || !acknowledgedLTRTokens.isEmpty {
            if #available(macOS 12.0, *) {
                if forceLTRRefresh {
                    // Loss-feedback recovery: drop long-term references and let the
                    // encoder emit a fresh reference (an IDR when none is acknowledged).
                    frameOptions[kVTEncodeFrameOptionKey_ForceLTRRefresh as String] = kCFBooleanTrue
                }
                if !acknowledgedLTRTokens.isEmpty {
                    frameOptions[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens as String] =
                        acknowledgedLTRTokens.map { NSNumber(value: $0) }
                }
            }
        }
        let frameProperties: CFDictionary? = frameOptions.isEmpty ? nil : frameOptions as CFDictionary
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)
        let fallbackDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, configSnapshot.expectedFrameRate)))
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: imageBuffer,
            presentationTimeStamp: pts,
            duration: dur.isValid ? dur : fallbackDuration,
            frameProperties: frameProperties,
            infoFlagsOut: nil,
            outputHandler: { [weak self] status, _, sample in
                guard let self else { return }
                guard status == noErr, let sample else {
                    if status == kVTInvalidSessionErr || status == kVTVideoEncoderMalfunctionErr {
                        self.rebuildSessionAfterFatalError(status: status, failedGeneration: generationSnapshot)
                        return
                    }
                    // Previously swallowed silently. Record it, and after a short
                    // run of failures force the next frame to be a keyframe so the
                    // stream can re-sync instead of degrading unbounded.
                    self.lock.lock()
                    self._encoderDiagnostics.encodeErrors += 1
                    self.consecutiveEncodeErrors += 1
                    if self.consecutiveEncodeErrors >= 5 {
                        self.shouldForceNextFrameKeyframe = true
                        self.consecutiveEncodeErrors = 0
                    }
                    self.lock.unlock()
                    return
                }
                self.handleEncodedSample(sample, generation: generationSnapshot, configSnapshot: configSnapshot)
            }
        )
        if status != noErr {
            lock.lock(); _encoderDiagnostics.encodeErrors += 1; lock.unlock()
            if status == kVTInvalidSessionErr || status == kVTVideoEncoderMalfunctionErr {
                rebuildSessionAfterFatalError(status: status, failedGeneration: generationSnapshot)
            }
            throw EncoderError.vtError(status)
        }
    }

    private func rebuildSessionAfterFatalError(status: OSStatus, failedGeneration: UInt64) {
        // Never call VTCompressionSessionInvalidate synchronously from inside
        // VideoToolbox's own outputHandler callback — hop to a dedicated serial queue.
        rebuildQueue.async { [weak self] in
            guard let self else { return }
            let cfgToRebuild: EncoderConfiguration? = self.lock.withLock {
                guard self._encoderState == .encoding,
                      self.sessionGeneration == failedGeneration,
                      self.consecutiveSessionRebuilds < Self.maxConsecutiveSessionRebuilds,
                      let cfg = self.configuration else { return nil }
                self.consecutiveSessionRebuilds += 1
                self._encoderDiagnostics.encodeErrors += 1
                return cfg
            }
            guard let cfgToRebuild else { return }
            self.logger.warning("VideoToolbox session error (OSStatus \(status)); rebuilding session automatically")
            do {
                try self.buildSession(configuration: cfgToRebuild)
                self.lock.withLock {
                    self.shouldForceNextFrameKeyframe = true
                    self._encoderDiagnostics.reconfigureCount += 1
                }
            } catch {
                self.logger.error("Automatic VideoToolbox session rebuild failed: \(error.localizedDescription, privacy: .public)")
                self.transition(to: .failed)
            }
        }
    }

    // MARK: - Session Setup

    @discardableResult
    private func setSessionProperty(
        _ session: VTCompressionSession,
        key: CFString,
        value: CFTypeRef?,
        label: String,
        ignoreUnsupported: Bool = false
    ) -> Bool {
        let status = VTSessionSetProperty(session, key: key, value: value)
        guard status != noErr else { return true }
        if ignoreUnsupported {
            logger.debug("Optional VideoToolbox property \(label, privacy: .public) not applied (OSStatus \(status))")
        } else {
            logger.warning("VTSessionSetProperty(\(label, privacy: .public)) failed (OSStatus \(status))")
        }
        return false
    }

    private func buildSession(configuration: EncoderConfiguration) throws {
        let existing = lock.withLock { () -> VTCompressionSession? in
            let current = self.session
            self.session = nil
            self.sessionGeneration &+= 1
            self.configuration = configuration
            self.ltrEnabled = false
            self.shouldForceLTRRefresh = false
            self.pendingLTRTokens.removeAll(keepingCapacity: true)
            self.acknowledgedLTRTokens.removeAll(keepingCapacity: true)
            return current
        }
        if let existing { VTCompressionSessionInvalidate(existing) }

        let codecType: CMVideoCodecType
        switch configuration.codec {
        case .h264: codecType = kCMVideoCodecType_H264
        case .hevc: codecType = kCMVideoCodecType_HEVC
        case .av1:  codecType = VideoEncoderCapabilities.av1CodecType
        }

        var newSession: VTCompressionSession?
        // Prefer Apple's media engine and the encoder's low-latency rate-control path.
        // ScreenCaptureKit already supplies IOSurface-backed YUV buffers, so this keeps
        // capture -> encode on the Apple-Silicon hardware path without a CPU copy.
        var encoderSpecification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ]
#if arch(arm64)
        // Every supported Apple-Silicon Mac has the required media engine. Requiring
        // it prevents an unnoticed software fallback from adding latency and heat.
        encoderSpecification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
#endif
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(configuration.width),
            height: Int32(configuration.height),
            codecType: codecType,
            encoderSpecification: encoderSpecification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )
        guard status == noErr, let created = newSession else {
            // Note: the caller (`configure`) owns the failed-state transition so it
            // can first attempt a codec fallback without emitting a spurious failure.
            throw EncoderError.sessionCreationFailed(status)
        }

        setSessionProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue, label: "RealTime")
        setSessionProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse, label: "AllowFrameReordering")
        setSessionProperty(created, key: kVTCompressionPropertyKey_AllowTemporalCompression, value: kCFBooleanTrue, label: "AllowTemporalCompression")
        // A live desktop stream must never build an unbounded look-ahead queue. One
        // frame absorbs scheduler jitter while still bounding encoder-added latency.
        setSessionProperty(created, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 1), label: "MaxFrameDelayCount")
        setSessionProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: configuration.expectedFrameRate), label: "ExpectedFrameRate")
        setSessionProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: configuration.averageBitrate), label: "AverageBitRate")
        setSessionProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: configuration.maxKeyframeInterval), label: "MaxKeyFrameInterval")
        let maxKFDuration = Double(max(1, configuration.maxKeyframeInterval)) / Double(max(1, configuration.expectedFrameRate))
        setSessionProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: maxKFDuration), label: "MaxKeyFrameIntervalDuration")

        // Long-term references are only wired for the hardware HEVC encoder (Main /
        // Main10). H.264, AV1 and the 4:4:4 text-sharpness profile stay on the
        // regular IDR/GOP path, and if the encoder rejects EnableLTR we fall back
        // to that path (ltrEnabled stays false) rather than half-enabling LTR.
        let ltrEligible = configuration.codec == .hevc
            && !configuration.textSharpness
            && VideoEncoderCapabilities.supportsHardwareHEVCEncode
        var ltrActive = false
        if ltrEligible {
            if #available(macOS 12.0, *) {
                ltrActive = setSessionProperty(
                    created,
                    key: kVTCompressionPropertyKey_EnableLTR,
                    value: kCFBooleanTrue,
                    label: "EnableLTR",
                    ignoreUnsupported: true
                )
            }
            if ltrActive, #available(macOS 13.0, *) {
                // Bounded reference pool (current + one long-term reference) keeps
                // encoder memory flat; sizing is advisory so a reject is not fatal.
                _ = setSessionProperty(
                    created,
                    key: kVTCompressionPropertyKey_ReferenceBufferCount,
                    value: NSNumber(value: 2),
                    label: "ReferenceBufferCount",
                    ignoreUnsupported: true
                )
            }
        }

        // NOTE: deliberately NOT setting kVTCompressionPropertyKey_DataRateLimits.
        // A hard peak cap clips keyframe/motion bursts and lowers quality. Rate is now
        // controlled by the adaptive bitrate controller (setBitrate), large frames are
        // fragmented for the unreliable channel, and the sender applies its own
        // backpressure — so a static peak cap only hurts quality.

        setSessionProperty(
            created,
            key: kVTCompressionPropertyKey_ProfileLevel,
            value: configuration.profileLevel as CFString,
            label: "ProfileLevel",
            ignoreUnsupported: configuration.textSharpness || configuration.codec == .av1
        )

        // The capture side explicitly normalizes SDR to sRGB/BT.709. Write the same
        // colorimetry into the compressed format description so every decoder expands
        // the luma range and applies the intended transfer function instead of guessing
        // from an untagged stream. This is especially important for dark UI content,
        // where a range/profile mismatch is immediately visible as a faded veil.
        setSessionProperty(
            created,
            key: kVTCompressionPropertyKey_ColorPrimaries,
            value: configuration.dynamicRange == .hdr10
                ? kCVImageBufferColorPrimaries_ITU_R_2020
                : kCVImageBufferColorPrimaries_ITU_R_709_2,
            label: "ColorPrimaries"
        )
        setSessionProperty(
            created,
            key: kVTCompressionPropertyKey_TransferFunction,
            value: configuration.dynamicRange == .hdr10
                ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
                : kCVImageBufferTransferFunction_sRGB,
            label: "TransferFunction"
        )
        setSessionProperty(
            created,
            key: kVTCompressionPropertyKey_YCbCrMatrix,
            value: configuration.dynamicRange == .hdr10
                ? kCVImageBufferYCbCrMatrix_ITU_R_2020
                : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            label: "YCbCrMatrix"
        )

        if configuration.dynamicRange == .hdr10 {
            setSessionProperty(
                created,
                key: kVTCompressionPropertyKey_OutputBitDepth,
                value: NSNumber(value: 10),
                label: "OutputBitDepth"
            )
            setSessionProperty(
                created,
                key: kVTCompressionPropertyKey_HDRMetadataInsertionMode,
                value: kVTHDRMetadataInsertionMode_Auto,
                label: "HDRMetadataInsertionMode"
            )
        }

        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(created)
        if prepareStatus != noErr {
            logger.warning("VTCompressionSessionPrepareToEncodeFrames returned OSStatus \(prepareStatus)")
        }
        // Assign the new session and read back any pending adaptive bitrate under the lock,
        // then apply it to the session *outside* the lock (VTSessionSetProperty must not run
        // while holding it). A nil value means the controller never lowered the rate, so the
        // freshly-built preset bitrate already stands.
        let (pendingBitrate, capturedBitrateGeneration) = lock.withLock { () -> (Int?, UInt64) in
            self.session = created
            self.ltrEnabled = ltrActive
            return (self.lastRequestedBitrate, self.bitrateGeneration)
        }
        if let pendingBitrate, pendingBitrate > 0 {
            let shouldApply = lock.withLock {
                self.session === created && self.bitrateGeneration == capturedBitrateGeneration
            }
            if shouldApply {
                setSessionProperty(created, key: kVTCompressionPropertyKey_AverageBitRate,
                                   value: NSNumber(value: pendingBitrate), label: "AverageBitRate")
                lock.withLock {
                    guard self.session === created, self.bitrateGeneration == capturedBitrateGeneration else { return }
                    _encoderDiagnostics.configuredBitrate = pendingBitrate
                }
            }
        }
    }

    // MARK: - Output Handling

    private func handleEncodedSample(
        _ sampleBuffer: CMSampleBuffer,
        generation: UInt64,
        configSnapshot cfg: EncoderConfiguration
    ) {
        let isCurrent = lock.withLock { sessionGeneration == generation }
        guard isCurrent else { return }
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        let isKeyframe: Bool = {
            let notSync = CMGetAttachment(sampleBuffer,
                                          key: kCMSampleAttachmentKey_NotSync,
                                          attachmentModeOut: nil) as? Bool
            return !(notSync ?? false)
        }()

        // Track the LTR acknowledgement token the encoder attaches to an LTR
        // frame. Nothing acknowledges it automatically: the client has no token
        // echo path, so an epoch is only acknowledged through
        // `acknowledgeLongTermReference(token:)` once delivery is confirmed.
        if #available(macOS 12.0, *) {
            if let token = CMGetAttachment(
                sampleBuffer,
                key: kVTSampleAttachmentKey_RequireLTRAcknowledgementToken,
                attachmentModeOut: nil
            ) as? NSNumber {
                lock.withLock {
                    guard ltrEnabled else { return }
                    pendingLTRTokens.append(token.intValue)
                    if pendingLTRTokens.count > Self.maxTrackedLTRTokens {
                        pendingLTRTokens.removeFirst(pendingLTRTokens.count - Self.maxTrackedLTRTokens)
                    }
                }
            }
        }

        var lengthAtOffset = 0
        var totalLength = 0
        var rawPointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0,
                                          lengthAtOffsetOut: &lengthAtOffset,
                                          totalLengthOut: &totalLength,
                                          dataPointerOut: &rawPointer) == kCMBlockBufferNoErr,
              totalLength > 0 else { return }

        let data: Data
        if let ptr = rawPointer, lengthAtOffset == totalLength {
            data = Data(bytes: ptr, count: totalLength)
        } else {
            var copied = Data(count: totalLength)
            let copyStatus = copied.withUnsafeMutableBytes { dst -> OSStatus in
                guard let base = dst.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: totalLength, destination: base)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return }
            data = copied
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)

        var parameterSets: Data?
        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            parameterSets = extractParameterSets(from: fmt, codec: cfg.codec)
        }

        let seqNum: UInt64 = lock.withLock {
            let n = sequenceNumber
            sequenceNumber += 1
            _encoderDiagnostics.encodedFrames += 1
            if isKeyframe { _encoderDiagnostics.keyframes += 1 }
            _encoderDiagnostics.lastEncodeTimestamp = Date()
            consecutiveEncodeErrors = 0   // a frame made it through; reset error run
            return n
        }

        let fallbackDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, cfg.expectedFrameRate)))
        let frame = EncodedFrame(
            codec: cfg.codec,
            data: data,
            isKeyframe: isKeyframe,
            presentationTimestamp: pts,
            duration: dur.isValid ? dur : fallbackDuration,
            width: cfg.width,
            height: cfg.height,
            sequenceNumber: seqNum,
            parameterSets: parameterSets,
            dynamicRange: cfg.dynamicRange
        )

        let receiver = lock.withLock { frameReceiver }
        receiver?.didEncode(frame)
    }

    private func extractParameterSets(from formatDesc: CMFormatDescription,
                                       codec: EncodedFrameCodec) -> Data? {
        var result = Data()
        let startCode: [UInt8] = [0, 0, 0, 1]

        switch codec {
        case .h264:
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc, parameterSetIndex: i,
                    parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let ptr {
                    result.append(contentsOf: startCode)
                    result.append(ptr, count: size)
                }
            }
        case .hevc:
            if #available(macOS 10.13, *) {
                var count = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc, parameterSetIndex: 0,
                    parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for i in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        formatDesc, parameterSetIndex: i,
                        parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    if let ptr {
                        result.append(contentsOf: startCode)
                        result.append(ptr, count: size)
                    }
                }
            }
        case .av1:
            // AV1 carries sequence header OBUs inline in the keyframe bitstream.
            return nil
        }
        return result.isEmpty ? nil : result
    }

    // MARK: - State Machine

    private func transition(to newState: EncoderState) {
        let continuations = lock.withLock { () -> [AsyncStream<EncoderState>.Continuation] in
            _encoderState = newState
            return Array(stateContinuations.values)
        }
        continuations.forEach { $0.yield(newState) }
    }
}

// MARK: - Errors

private enum EncoderError: LocalizedError {
    case notConfigured
    case notEncoding
    case noImageBuffer
    case sessionCreationFailed(OSStatus)
    case vtError(OSStatus)

    var errorDescription: String? {
        switch self {
        case .notConfigured:             return "Encoder is not configured."
        case .notEncoding:               return "Encoder is not currently encoding."
        case .noImageBuffer:             return "Sample buffer contains no image buffer."
        case .sessionCreationFailed(let c): return "VTCompressionSession creation failed (OSStatus \(c))."
        case .vtError(let c):            return "VideoToolbox encode error (OSStatus \(c))."
        }
    }
}
#endif
