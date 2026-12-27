import Copus
import Foundation

/// Thin Swift wrappers over the vendored libopus (Sources/Copus). PCM is interleaved
/// Float32 in [-1, 1]. Opus only accepts 8/12/16/24/48 kHz and fixed frame sizes, so the
/// encoder buffers input into 20 ms frames and emits one packet per frame; callers gate
/// on `OpusAudioCodec.supports(sampleRate:channelCount:)` and fall back to AAC otherwise.
public enum OpusAudioCodec {
    public static let supportedSampleRates: Set<Int> = [8000, 12000, 16000, 24000, 48000]

    public static func supports(sampleRate: Int, channelCount: Int) -> Bool {
        supportedSampleRates.contains(sampleRate) && (1...2).contains(channelCount)
    }
}

public final class OpusAudioEncoder {
    private var encoder: OpaquePointer?
    private let sampleRate: Int
    private let channels: Int
    private let targetBitrate: Int
    private let frameSize: Int        // samples per channel per packet (20 ms)
    private var pending: [Float] = [] // interleaved sample buffer
    private var pendingHead: Int = 0  // head index for O(1) amortized consumption
    private var encodedScratch: [UInt8] = [UInt8](repeating: 0, count: 4000)

    /// Number of interleaved Float32 samples currently buffered and awaiting a full 20 ms frame.
    public var pendingSampleCount: Int {
        pending.count - pendingHead
    }

    /// Returns nil for unsupported rate/channel combinations (caller falls back to AAC).
    public init?(sampleRate: Int, channelCount: Int, bitrate: Int = 0) {
        guard OpusAudioCodec.supports(sampleRate: sampleRate, channelCount: channelCount) else { return nil }
        self.sampleRate = sampleRate
        self.channels = channelCount
        self.frameSize = sampleRate / 50
        self.targetBitrate = bitrate > 0 ? bitrate : (channelCount == 1 ? 64_000 : 96_000)
        var err: Int32 = 0
        guard let enc = opus_encoder_create(Int32(sampleRate), Int32(channelCount),
                                            OPUS_APPLICATION_RESTRICTED_LOWDELAY, &err),
              err == OPUS_OK else { return nil }
        encoder = enc
        _ = copus_encoder_set_bitrate(enc, Int32(self.targetBitrate))
        pending.reserveCapacity(self.frameSize * channelCount * 4)
    }

    deinit { if let encoder { opus_encoder_destroy(encoder) } }

    /// Clears buffered partial samples and resets the libopus encoder state in-place for
    /// clean recovery after a silence gap or transport interruption.
    ///
    /// Note: `opus_encoder_ctl(..., OPUS_RESET_STATE)` is a C variadic function that Swift
    /// cannot invoke directly without a C shim in `Sources/Copus/copus_helpers.c`. Calling
    /// `opus_encoder_init` in-place followed by `copus_encoder_set_bitrate` performs the
    /// equivalent zero-allocation state reset while preserving the configured bitrate.
    public func reset() {
        pending.removeAll(keepingCapacity: true)
        pendingHead = 0
        guard let encoder else { return }
        _ = opus_encoder_init(
            encoder,
            Int32(sampleRate),
            Int32(channels),
            OPUS_APPLICATION_RESTRICTED_LOWDELAY
        )
        _ = copus_encoder_set_bitrate(encoder, Int32(targetBitrate))
    }

    /// Append interleaved PCM and return zero or more complete Opus packets.
    public func encode(_ pcm: [Float]) -> [Data] {
        guard let encoder else { return [] }
        let perFrame = frameSize * channels
        guard perFrame > 0 else { return [] }

        if !pcm.isEmpty {
            compactPendingIfNeeded(perFrame: perFrame)
            pending.append(contentsOf: pcm)
        }

        let available = pending.count - pendingHead
        guard available >= perFrame else { return [] }

        let packetCount = available / perFrame
        var packets: [Data] = []
        packets.reserveCapacity(packetCount)

        var head = pendingHead
        let frameSamples = Int32(frameSize)

        pending.withUnsafeBufferPointer { fb in
            guard let inputBase = fb.baseAddress else { return }
            let totalCount = fb.count
            encodedScratch.withUnsafeMutableBufferPointer { ob in
                guard let outputBase = ob.baseAddress else { return }
                let maxOutputBytes = Int32(ob.count)
                while totalCount - head >= perFrame {
                    let n = opus_encode_float(
                        encoder,
                        inputBase.advanced(by: head),
                        frameSamples,
                        outputBase,
                        maxOutputBytes
                    )
                    head += perFrame
                    if n > 0 {
                        packets.append(Data(bytes: outputBase, count: Int(n)))
                    }
                }
            }
        }
        pendingHead = head

        compactPendingIfNeeded(perFrame: perFrame)
        return packets
    }

    private func compactPendingIfNeeded(perFrame: Int) {
        guard pendingHead > 0 else { return }
        if pendingHead >= pending.count {
            pending.removeAll(keepingCapacity: true)
            pendingHead = 0
        } else if pendingHead >= max(perFrame * 4, pending.count / 2) {
            pending.removeFirst(pendingHead)
            pendingHead = 0
        }
    }
}

public final class OpusAudioDecoder {
    private var decoder: OpaquePointer?
    private let sampleRate: Int
    private let channels: Int
    private var decodedScratch: [Float]
    private static let maxFrameSize = 5760 // 120 ms @ 48 kHz — Opus's largest packet

    public init?(sampleRate: Int, channelCount: Int) {
        guard OpusAudioCodec.supports(sampleRate: sampleRate, channelCount: channelCount) else { return nil }
        self.sampleRate = sampleRate
        self.channels = channelCount
        self.decodedScratch = [Float](repeating: 0, count: Self.maxFrameSize * channelCount)
        var err: Int32 = 0
        decoder = opus_decoder_create(Int32(sampleRate), Int32(channelCount), &err)
        guard err == OPUS_OK, decoder != nil else { return nil }
    }

    deinit { if let decoder { opus_decoder_destroy(decoder) } }

    /// Resets the libopus decoder state in-place for clean silence-gap or packet-loss recovery.
    public func reset() {
        guard let decoder else { return }
        _ = opus_decoder_init(decoder, Int32(sampleRate), Int32(channels))
    }

    /// Decode one Opus packet into interleaved Float32 PCM (nil on error).
    public func decode(_ packet: Data) -> [Float]? {
        guard let decoder, !packet.isEmpty else { return nil }
        let n = packet.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32 in
            decodedScratch.withUnsafeMutableBufferPointer { ob in
                opus_decode_float(
                    decoder,
                    raw.bindMemory(to: UInt8.self).baseAddress!,
                    Int32(packet.count),
                    ob.baseAddress!,
                    Int32(Self.maxFrameSize),
                    0
                )
            }
        }
        guard n > 0 else { return nil }
        return Array(decodedScratch[0..<(Int(n) * channels)])
    }
}
