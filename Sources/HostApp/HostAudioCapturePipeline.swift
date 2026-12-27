#if os(macOS)
import Accelerate
@preconcurrency import AVFoundation
import CaptureEngine
@preconcurrency import CoreMedia
import Foundation
import os
import SharedProtocol
import TransportWebRTC

/// Receives raw Float32 PCM audio from ScreenCaptureKit, encodes it to Opus or AAC-LC,
/// and ships it as AudioFrameMessage over the data channel.
/// Activated only when the negotiated session declares supportsAudio.
actor HostAudioCapturePipeline: CaptureAudioReceiver {

    private var sessionID: UUID?
    private var sendEnvelope: ((DataChannelEnvelope) throws -> Void)?
    private var frameCounter: UInt64 = 0
    private var sessionStartTime: TimeInterval = 0

    private var encoder: AVAudioConverter?
    private var encoderInputFormat: AVAudioFormat?
    private var aacFallbackConverter: AVAudioConverter?
    private var aacFallbackSourceFormat: AVAudioFormat?

    // Opus is preferred when the client negotiated it (lower latency than AAC); the
    // pipeline still falls back to AAC per-stream if the rate/channels aren't Opus-compatible.
    private var preferOpus = false
    private var opusEncoder: OpusAudioEncoder?
    private var opusFormatKey = ""
    private var interleavedScratch: [Float] = []
    private var planarCopyScratch: [Float] = []

    // ScreenCaptureKit delivers audio continuously, silence included, and encoding and
    // sending that silence was ~15% of the host's streaming CPU (plus decoding on the
    // client). The silence gate runs *before* the actor hop so silent buffers never wake
    // the actor at all. Starting at 0 sends the first second so the client's audio engine
    // is already warm when the first sound arrives.
    static let silenceThreshold: Float = 1.0 / 32_768 // one 16-bit step, about -90 dBFS
    static let silenceHangover: TimeInterval = 1.0

    private struct GateState: Sendable {
        var active = false
        var silentFor: TimeInterval = 0
        var wasGated = false
    }
    private let gateLock = OSAllocatedUnfairLock(initialState: GateState())

    // MARK: - Session lifecycle

    func activate(sessionID: UUID, preferOpus: Bool, send: @escaping (DataChannelEnvelope) throws -> Void) {
        self.sessionID = sessionID
        self.sendEnvelope = send
        self.frameCounter = 0
        self.sessionStartTime = CACurrentMediaTime()
        self.preferOpus = preferOpus
        gateLock.withLock {
            $0 = GateState(active: true, silentFor: 0, wasGated: false)
        }
        encoder = nil
        encoderInputFormat = nil
        aacFallbackConverter = nil
        aacFallbackSourceFormat = nil
        opusEncoder = nil
        opusFormatKey = ""
    }

    func deactivate() {
        gateLock.withLock {
            $0 = GateState(active: false, silentFor: 0, wasGated: false)
        }
        sessionID = nil
        sendEnvelope = nil
        encoder = nil
        encoderInputFormat = nil
        aacFallbackConverter = nil
        aacFallbackSourceFormat = nil
        opusEncoder = nil
        opusFormatKey = ""
        interleavedScratch.removeAll(keepingCapacity: false)
        planarCopyScratch.removeAll(keepingCapacity: false)
    }

    // MARK: - CaptureAudioReceiver

    nonisolated func didCaptureAudioBuffer(_ sampleBuffer: CMSampleBuffer) async {
        // Fast-path silence gate BEFORE hopping into the actor.
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee else { return }

        let sampleRate = Double(asbd.mSampleRate)
        let channelCount = Int(asbd.mChannelsPerFrame)
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard sampleRate > 0, channelCount > 0, numFrames > 0 else { return }

        let isFloat32NonInterleaved = Self.isFloat32NonInterleavedPCM(asbd)
        var resumedFromSilence = false

        if isFloat32NonInterleaved {
            let check = Self.checkSilence(
                sampleBuffer: sampleBuffer,
                channelCount: channelCount,
                frameCount: numFrames,
                sampleRate: sampleRate,
                gateLock: gateLock
            )
            if check.shouldDrop { return }
            resumedFromSilence = check.resumedFromSilence
        } else {
            let active = gateLock.withLock { $0.active }
            guard active else { return }
        }

        await processAudioBuffer(
            sampleBuffer,
            asbd: asbd,
            sampleRate: sampleRate,
            channelCount: channelCount,
            numFrames: numFrames,
            isFloat32NonInterleaved: isFloat32NonInterleaved,
            resumedFromSilence: resumedFromSilence
        )
    }

    private func processAudioBuffer(
        _ sampleBuffer: CMSampleBuffer,
        asbd: AudioStreamBasicDescription,
        sampleRate: Double,
        channelCount: Int,
        numFrames: Int,
        isFloat32NonInterleaved: Bool,
        resumedFromSilence: Bool
    ) {
        guard let sessionID, let sendEnvelope else { return }

        if resumedFromSilence {
            // Clear stale encoder history after a silence gap to avoid pop/bleed.
            opusEncoder?.reset()
            encoder?.reset()
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let sampleTime = (pts.value == 0 && pts.timescale == 0)
            ? CACurrentMediaTime() - sessionStartTime
            : CMTimeGetSeconds(pts)

        guard isFloat32NonInterleaved else {
            // Validate/convert non-Float32 or interleaved PCM formats safely.
            guard let convertedPCM = convertToFloat32NonInterleaved(sampleBuffer, asbd: asbd, frameCount: numFrames) else { return }
            var peak: Float = 0
            if let chData = convertedPCM.floatChannelData {
                for ch in 0..<channelCount {
                    var chPeak: Float = 0
                    vDSP_maxmgv(chData[ch], 1, &chPeak, vDSP_Length(convertedPCM.frameLength))
                    peak = max(peak, chPeak)
                }
            }
            let measuredPeak = peak
            let (drop, resumed) = gateLock.withLock { state -> (Bool, Bool) in
                if measuredPeak > Self.silenceThreshold {
                    let wasGated = state.wasGated
                    state.wasGated = false
                    state.silentFor = 0
                    return (false, wasGated)
                }
                state.silentFor += Double(convertedPCM.frameLength) / sampleRate
                if state.silentFor > Self.silenceHangover {
                    state.wasGated = true
                    return (true, false)
                }
                return (false, false)
            }
            if drop { return }
            if resumed {
                opusEncoder?.reset()
                encoder?.reset()
            }

            if preferOpus, let packets = encodePCMBufferToOpus(convertedPCM, sampleRate: sampleRate, channelCount: channelCount) {
                sendOpusPackets(packets, sampleTime: sampleTime, sampleRate: sampleRate, channelCount: channelCount, sessionID: sessionID, sendEnvelope: sendEnvelope)
                return
            }
            if let aacData = encodePCMBufferToAAC(convertedPCM, sampleRate: sampleRate, channelCount: channelCount) {
                sendAACData(aacData, sampleTime: sampleTime, sampleRate: sampleRate, channelCount: channelCount, sessionID: sessionID, sendEnvelope: sendEnvelope)
            }
            return
        }

        // Opus path: one capture buffer may yield zero or more 20 ms packets; each is its
        // own AudioFrameMessage. `encodeToOpus` returns nil only when Opus can't be used
        // for this stream (rate/channels) — then we fall through to AAC.
        if preferOpus,
           let sampleCount = loadPlanarSamples(sampleBuffer, channelCount: channelCount, frameCount: numFrames),
           let packets = encodePlanarToOpus(sampleCount: sampleCount, sampleRate: sampleRate, channelCount: channelCount) {
            sendOpusPackets(packets, sampleTime: sampleTime, sampleRate: sampleRate, channelCount: channelCount, sessionID: sessionID, sendEnvelope: sendEnvelope)
            return
        }

        guard let aacData = encodeToAAC(sampleBuffer, sampleRate: sampleRate, channelCount: channelCount, numFrames: numFrames) else { return }
        sendAACData(aacData, sampleTime: sampleTime, sampleRate: sampleRate, channelCount: channelCount, sessionID: sessionID, sendEnvelope: sendEnvelope)
    }

    private func sendOpusPackets(
        _ packets: [Data],
        sampleTime: Double,
        sampleRate: Double,
        channelCount: Int,
        sessionID: UUID,
        sendEnvelope: (DataChannelEnvelope) throws -> Void
    ) {
        for (index, packet) in packets.enumerated() {
            let message = AudioFrameMessage(
                frameID: frameCounter,
                sampleTime: sampleTime + Double(index) * 0.020,
                audioData: packet,
                sampleRate: sampleRate,
                channelCount: channelCount,
                codec: "opus"
            )
            frameCounter += 1
            if let envelope = try? DataChannelEnvelope.audioFrame(message, sessionID: sessionID) {
                try? sendEnvelope(envelope)
            }
        }
    }

    private func sendAACData(
        _ aacData: Data,
        sampleTime: Double,
        sampleRate: Double,
        channelCount: Int,
        sessionID: UUID,
        sendEnvelope: (DataChannelEnvelope) throws -> Void
    ) {
        let message = AudioFrameMessage(
            frameID: frameCounter,
            sampleTime: sampleTime,
            audioData: aacData,
            sampleRate: sampleRate,
            channelCount: channelCount,
            codec: "aac"
        )
        frameCounter += 1

        guard let envelope = try? DataChannelEnvelope.audioFrame(message, sessionID: sessionID) else { return }
        try? sendEnvelope(envelope)
    }

    // MARK: - Format & Silence Helpers

    private nonisolated static func isFloat32NonInterleavedPCM(_ asbd: AudioStreamBasicDescription) -> Bool {
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return false }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        return isFloat && isNonInterleaved && asbd.mBitsPerChannel == 32
    }

    private nonisolated static func checkSilence(
        sampleBuffer: CMSampleBuffer,
        channelCount: Int,
        frameCount: Int,
        sampleRate: Double,
        gateLock: OSAllocatedUnfairLock<GateState>
    ) -> (shouldDrop: Bool, resumedFromSilence: Bool) {
        let active = gateLock.withLock { $0.active }
        guard active else { return (true, false) }

        let totalFloats = frameCount * channelCount
        let requiredBytes = totalFloats * MemoryLayout<Float>.size
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return (true, false) }

        var lengthAtOffset = 0
        var totalLength = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &pointer
        ) == kCMBlockBufferNoErr,
              totalLength >= requiredBytes else {
            return (true, false)
        }

        var peak: Float = 0
        if let pointer, lengthAtOffset == totalLength {
            let floatPtr = UnsafeRawPointer(pointer).assumingMemoryBound(to: Float.self)
            vDSP_maxmgv(floatPtr, 1, &peak, vDSP_Length(totalFloats))
        } else {
            // Fragmented CMBlockBuffer: copy safely via CMBlockBufferCopyDataBytes before scanning.
            var scratch = [Float](repeating: 0, count: totalFloats)
            let copyStatus = scratch.withUnsafeMutableBytes { dst -> OSStatus in
                guard let base = dst.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: requiredBytes, destination: base)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return (true, false) }
            scratch.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    vDSP_maxmgv(base, 1, &peak, vDSP_Length(totalFloats))
                }
            }
        }

        let measuredPeak = peak
        return gateLock.withLock { state in
            if measuredPeak > Self.silenceThreshold {
                let resumed = state.wasGated
                state.wasGated = false
                state.silentFor = 0
                return (false, resumed)
            }
            state.silentFor += Double(frameCount) / sampleRate
            if state.silentFor > Self.silenceHangover {
                state.wasGated = true
                return (true, false)
            }
            return (false, false)
        }
    }

    /// Reads planar Float32 samples into `planarCopyScratch`, handling fragmented
    /// `CMBlockBuffer`s safely with `CMBlockBufferCopyDataBytes`.
    private func loadPlanarSamples(_ sampleBuffer: CMSampleBuffer, channelCount: Int, frameCount: Int) -> Int? {
        let totalFloats = frameCount * channelCount
        let requiredBytes = totalFloats * MemoryLayout<Float>.size
        guard totalFloats > 0, let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        var lengthAtOffset = 0
        var totalLength = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &pointer
        ) == kCMBlockBufferNoErr,
              totalLength >= requiredBytes else { return nil }

        if planarCopyScratch.count < totalFloats {
            planarCopyScratch = [Float](repeating: 0, count: totalFloats)
        }

        let copyOK = planarCopyScratch.withUnsafeMutableBytes { dst -> Bool in
            guard let base = dst.baseAddress else { return false }
            if let pointer, lengthAtOffset == totalLength {
                memcpy(base, pointer, requiredBytes)
                return true
            }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: requiredBytes, destination: base) == kCMBlockBufferNoErr
        }
        return copyOK ? totalFloats : nil
    }

    // MARK: - Opus Encoding

    private func ensureOpusEncoder(sampleRate: Double, channelCount: Int) -> OpusAudioEncoder? {
        let key = "\(sampleRate)_\(channelCount)"
        if opusFormatKey != key {
            opusFormatKey = key
            opusEncoder = OpusAudioEncoder(sampleRate: Int(sampleRate), channelCount: channelCount)
        }
        return opusEncoder
    }

    /// Encodes samples stored in `planarCopyScratch` into Opus packets using the reusable
    /// `interleavedScratch` buffer.
    private func encodePlanarToOpus(sampleCount: Int, sampleRate: Double, channelCount: Int) -> [Data]? {
        guard let enc = ensureOpusEncoder(sampleRate: sampleRate, channelCount: channelCount) else { return nil }
        let frames = sampleCount / channelCount
        if interleavedScratch.count != sampleCount {
            interleavedScratch = [Float](repeating: 0, count: sampleCount)
        }
        for c in 0..<channelCount {
            let srcOffset = c * frames
            for f in 0..<frames {
                interleavedScratch[f * channelCount + c] = planarCopyScratch[srcOffset + f]
            }
        }
        return enc.encode(interleavedScratch)
    }

    private func encodePCMBufferToOpus(_ pcmBuffer: AVAudioPCMBuffer, sampleRate: Double, channelCount: Int) -> [Data]? {
        guard let enc = ensureOpusEncoder(sampleRate: sampleRate, channelCount: channelCount),
              let floatChannelData = pcmBuffer.floatChannelData else { return nil }
        let frames = Int(pcmBuffer.frameLength)
        let total = frames * channelCount
        if interleavedScratch.count != total {
            interleavedScratch = [Float](repeating: 0, count: total)
        }
        for c in 0..<channelCount {
            let src = floatChannelData[c]
            for f in 0..<frames {
                interleavedScratch[f * channelCount + c] = src[f]
            }
        }
        return enc.encode(interleavedScratch)
    }

    // MARK: - Format Conversion Fallback

    private func convertToFloat32NonInterleaved(
        _ sampleBuffer: CMSampleBuffer,
        asbd: AudioStreamBasicDescription,
        frameCount: Int
    ) -> AVAudioPCMBuffer? {
        var mutableASBD = asbd
        guard let sourceFormat = AVAudioFormat(streamDescription: &mutableASBD),
              let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sourceFormat.sampleRate,
                channels: sourceFormat.channelCount,
                interleaved: false
              ),
              let sourcePCM = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let targetPCM = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return nil
        }
        sourcePCM.frameLength = AVAudioFrameCount(frameCount)

        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: sourcePCM.mutableAudioBufferList
        )
        guard copyStatus == noErr else { return nil }

        if aacFallbackConverter == nil || aacFallbackSourceFormat != sourceFormat {
            aacFallbackConverter = AVAudioConverter(from: sourceFormat, to: targetFormat)
            aacFallbackSourceFormat = sourceFormat
        }
        guard let converter = aacFallbackConverter else { return nil }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: targetPCM, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return sourcePCM
        }
        guard status != .error, targetPCM.frameLength > 0 else { return nil }
        return targetPCM
    }

    // MARK: - AAC Encoding

    private func encodeToAAC(_ sampleBuffer: CMSampleBuffer, sampleRate: Double, channelCount: Int, numFrames: Int) -> Data? {
        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channelCount),
            interleaved: false
        ),
              let pcmBuffer = extractPCMBuffer(from: sampleBuffer, format: inputFormat, frameCount: numFrames) else {
            return nil
        }
        return encodePCMBufferToAAC(pcmBuffer, sampleRate: sampleRate, channelCount: channelCount)
    }

    private func encodePCMBufferToAAC(_ pcmBuffer: AVAudioPCMBuffer, sampleRate: Double, channelCount: Int) -> Data? {
        let inputFormat = pcmBuffer.format
        if encoder == nil || encoderInputFormat != inputFormat {
            guard let newEncoder = makeAACEncoder(from: inputFormat) else { return nil }
            encoder = newEncoder
            encoderInputFormat = inputFormat
        }
        guard let enc = encoder else { return nil }
        return encodeBuffer(pcmBuffer, using: enc)
    }

    private func makeAACEncoder(from inputFormat: AVAudioFormat) -> AVAudioConverter? {
        let channelCount = Int(inputFormat.channelCount)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: inputFormat.sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVEncoderBitRateKey: channelCount == 1 ? 64_000 : 128_000,
        ]
        guard let outputFormat = AVAudioFormat(settings: outputSettings) else { return nil }
        return AVAudioConverter(from: inputFormat, to: outputFormat)
    }

    private func extractPCMBuffer(from sampleBuffer: CMSampleBuffer, format: AVAudioFormat, frameCount: Int) -> AVAudioPCMBuffer? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        let channelCount = Int(format.channelCount)
        let totalFloats = frameCount * channelCount
        let requiredBytes = totalFloats * MemoryLayout<Float32>.size

        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer, atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, totalLength >= requiredBytes else { return nil }

        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let floatChannelData = pcmBuffer.floatChannelData else { return nil }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)

        if let dataPointer, lengthAtOffset == totalLength {
            // Contiguous buffer fast path: [ch0_0..ch0_N][ch1_0..ch1_N]
            dataPointer.withMemoryRebound(to: Float32.self, capacity: totalFloats) { src in
                for ch in 0..<channelCount {
                    floatChannelData[ch].update(from: src.advanced(by: ch * frameCount), count: frameCount)
                }
            }
        } else {
            // Fragmented CMBlockBuffer: copy safely via CMBlockBufferCopyDataBytes.
            if planarCopyScratch.count < totalFloats {
                planarCopyScratch = [Float](repeating: 0, count: totalFloats)
            }
            let copyStatus = planarCopyScratch.withUnsafeMutableBytes { dst -> OSStatus in
                guard let base = dst.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: requiredBytes, destination: base)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return nil }
            planarCopyScratch.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                for ch in 0..<channelCount {
                    floatChannelData[ch].update(from: base.advanced(by: ch * frameCount), count: frameCount)
                }
            }
        }

        return pcmBuffer
    }

    private func encodeBuffer(_ pcmBuffer: AVAudioPCMBuffer, using converter: AVAudioConverter) -> Data? {
        let maxPacketSize = converter.maximumOutputPacketSize
        guard maxPacketSize > 0 else { return nil }
        // Size output packet capacity dynamically for the incoming frame count and
        // drain any additional packets emitted by the converter.
        let estimatedPackets = max(1, Int((Double(pcmBuffer.frameLength) / 1024.0).rounded(.up)) + 1)
        let outputBuffer = AVAudioCompressedBuffer(
            format: converter.outputFormat,
            packetCapacity: AVAudioPacketCount(estimatedPackets),
            maximumPacketSize: maxPacketSize
        )

        var combined = Data()
        var inputConsumed = false
        var error: NSError?
        while true {
            let status = converter.convert(to: outputBuffer, error: &error) { _, inputStatus in
                if inputConsumed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                inputConsumed = true
                inputStatus.pointee = .haveData
                return pcmBuffer
            }
            if outputBuffer.byteLength > 0 {
                combined.append(
                    outputBuffer.data.assumingMemoryBound(to: UInt8.self),
                    count: Int(outputBuffer.byteLength)
                )
            }
            if status == .error || status == .endOfStream || status == .inputRanDry || outputBuffer.byteLength == 0 {
                break
            }
            if inputConsumed && status != .haveData {
                break
            }
        }

        return combined.isEmpty ? nil : combined
    }
}
#endif
