#if os(macOS)
import Accelerate
@preconcurrency import AVFoundation
import CaptureEngine
@preconcurrency import CoreMedia
import Foundation
import SharedProtocol
import TransportWebRTC

/// Receives raw Float32 PCM audio from ScreenCaptureKit, encodes it to AAC-LC,
/// and ships it as AudioFrameMessage over the data channel.
/// Activated only when the negotiated session declares supportsAudio.
actor HostAudioCapturePipeline: @preconcurrency CaptureAudioReceiver {

    private var sessionID: UUID?
    private var sendEnvelope: ((DataChannelEnvelope) throws -> Void)?
    private var frameCounter: UInt64 = 0
    private var sessionStartTime: TimeInterval = 0

    private var encoder: AVAudioConverter?
    private var encoderInputFormat: AVAudioFormat?

    // Opus is preferred when the client negotiated it (lower latency than AAC); the
    // pipeline still falls back to AAC per-stream if the rate/channels aren't Opus-compatible.
    private var preferOpus = false
    private var opusEncoder: OpusAudioEncoder?
    private var opusFormatKey = ""

    // ScreenCaptureKit delivers audio continuously, silence included, and encoding and
    // sending that silence was ~15% of the host's streaming CPU (plus decoding on the
    // client). Sending pauses once input has been silent for `silenceHangover` and resumes
    // with the next sound; the client plays whatever arrives back to back, so a gap is
    // just silence. Starting at 0 sends the first second, so the client's audio engine is
    // already up when the first sound arrives.
    static let silenceThreshold: Float = 1.0 / 32_768 // one 16-bit step, about -90 dBFS
    static let silenceHangover: TimeInterval = 1.0
    private var silentFor: TimeInterval = 0

    // MARK: - Session lifecycle

    func activate(sessionID: UUID, preferOpus: Bool, send: @escaping (DataChannelEnvelope) throws -> Void) {
        self.sessionID = sessionID
        self.sendEnvelope = send
        self.frameCounter = 0
        self.sessionStartTime = CACurrentMediaTime()
        self.preferOpus = preferOpus
        silentFor = 0
        encoder = nil
        encoderInputFormat = nil
        opusEncoder = nil
        opusFormatKey = ""
    }

    func deactivate() {
        sessionID = nil
        sendEnvelope = nil
        encoder = nil
        encoderInputFormat = nil
        opusEncoder = nil
        opusFormatKey = ""
    }

    // MARK: - CaptureAudioReceiver

    func didCaptureAudioBuffer(_ sampleBuffer: CMSampleBuffer) async {
        guard let sessionID, let sendEnvelope else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let sampleTime = (pts.value == 0 && pts.timescale == 0)
            ? CACurrentMediaTime() - sessionStartTime
            : CMTimeGetSeconds(pts)

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee else { return }

        let sampleRate = Double(asbd.mSampleRate)
        let channelCount = Int(asbd.mChannelsPerFrame)
        guard sampleRate > 0, channelCount > 0,
              let samples = planarSamples(sampleBuffer, channelCount: channelCount) else { return }

        var peak: Float = 0
        vDSP_maxmgv(samples.baseAddress!, 1, &peak, vDSP_Length(samples.count))
        if peak > Self.silenceThreshold {
            silentFor = 0
        } else {
            silentFor += Double(samples.count / channelCount) / sampleRate
            if silentFor > Self.silenceHangover { return }
        }

        // Opus path: one capture buffer may yield zero or more 20 ms packets; each is its
        // own AudioFrameMessage. `encodeToOpus` returns nil only when Opus can't be used
        // for this stream (rate/channels) — then we fall through to AAC.
        if preferOpus, let packets = encodeToOpus(samples, sampleRate: sampleRate, channelCount: channelCount) {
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
            return
        }

        guard let aacData = encodeToAAC(sampleBuffer, sampleRate: sampleRate, channelCount: channelCount) else { return }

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

    // MARK: - Opus Encoding

    /// Returns Opus packets (possibly empty while buffering a 20 ms frame), or nil if Opus
    /// can't encode this stream's rate/channels — signalling the caller to use AAC.
    private func encodeToOpus(_ planar: UnsafeBufferPointer<Float>, sampleRate: Double, channelCount: Int) -> [Data]? {
        let key = "\(sampleRate)_\(channelCount)"
        if opusFormatKey != key {
            opusFormatKey = key
            opusEncoder = OpusAudioEncoder(sampleRate: Int(sampleRate), channelCount: channelCount)
        }
        guard let enc = opusEncoder else { return nil } // unsupported rate/channels → AAC
        // Opus takes interleaved PCM: interleave straight from the capture buffer, one copy
        // (this used to go through a throwaway AVAudioPCMBuffer first).
        let frames = planar.count / channelCount
        var interleaved = [Float](repeating: 0, count: planar.count)
        for c in 0..<channelCount {
            for f in 0..<frames {
                interleaved[f * channelCount + c] = planar[c * frames + f]
            }
        }
        return enc.encode(interleaved)
    }

    /// The capture buffer's Float32 samples in ScreenCaptureKit's planar layout
    /// ([ch0_0..ch0_N][ch1_0..ch1_N]), without copying. Valid while `sampleBuffer` lives.
    private func planarSamples(_ sampleBuffer: CMSampleBuffer, channelCount: Int) -> UnsafeBufferPointer<Float>? {
        let count = CMSampleBufferGetNumSamples(sampleBuffer) * channelCount
        guard count > 0, let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &length,
                                          totalLengthOut: nil, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
              let pointer, length >= count * MemoryLayout<Float>.size else { return nil }
        return UnsafeBufferPointer(start: UnsafeRawPointer(pointer).assumingMemoryBound(to: Float.self), count: count)
    }

    // MARK: - AAC Encoding

    private func encodeToAAC(_ sampleBuffer: CMSampleBuffer, sampleRate: Double, channelCount: Int) -> Data? {
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0 else { return nil }

        guard sampleRate > 0, channelCount > 0,
              let inputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: AVAudioChannelCount(channelCount),
                interleaved: false
              ) else { return nil }

        if encoder == nil || encoderInputFormat != inputFormat {
            guard let newEncoder = makeAACEncoder(from: inputFormat) else { return nil }
            encoder = newEncoder
            encoderInputFormat = inputFormat
        }
        guard let enc = encoder else { return nil }

        guard let pcmBuffer = extractPCMBuffer(from: sampleBuffer, format: inputFormat, frameCount: numSamples) else { return nil }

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

        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer, atOffset: 0,
            lengthAtOffsetOut: nil, totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let dataPointer else { return nil }

        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else { return nil }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)

        let channelCount = Int(format.channelCount)
        let float32Samples = totalLength / MemoryLayout<Float32>.size
        guard float32Samples >= frameCount * channelCount else { return nil }

        // SCKit non-interleaved layout: [ch0_0..ch0_N][ch1_0..ch1_N]
        dataPointer.withMemoryRebound(to: Float32.self, capacity: float32Samples) { src in
            guard let floatChannelData = pcmBuffer.floatChannelData else { return }
            for ch in 0..<channelCount {
                floatChannelData[ch].update(from: src.advanced(by: ch * frameCount), count: frameCount)
            }
        }

        return pcmBuffer
    }

    private func encodeBuffer(_ pcmBuffer: AVAudioPCMBuffer, using converter: AVAudioConverter) -> Data? {
        let maxPacketSize = converter.maximumOutputPacketSize
        guard maxPacketSize > 0 else { return nil }
        let outputBuffer = AVAudioCompressedBuffer(
            format: converter.outputFormat,
            packetCapacity: 1,
            maximumPacketSize: maxPacketSize
        )

        var inputConsumed = false
        var error: NSError?
        let status = converter.convert(to: outputBuffer, error: &error) { _, inputStatus in
            if inputConsumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            inputConsumed = true
            inputStatus.pointee = .haveData
            return pcmBuffer
        }

        guard status != .error, outputBuffer.byteLength > 0 else { return nil }
        return Data(bytes: outputBuffer.data, count: Int(outputBuffer.byteLength))
    }
}
#endif
