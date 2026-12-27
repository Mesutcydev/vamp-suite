import Foundation

/// Additive per-frame stage timing metadata for end-to-end latency diagnostics
/// (`capture -> encode -> wire -> decode -> present`).
///
/// All timestamps are optional and expressed in milliseconds on a consistent clock domain
/// per endpoint so peers can populate whichever stages they observe while remaining
/// wire-compatible with v1 peers that omit timing metadata.
public struct FrameTimingMetadata: Codable, Hashable, Sendable {
    public var frameIndex: UInt64
    public var displayID: UInt16
    public var captureTimestampMs: Double?
    public var encodeStartTimestampMs: Double?
    public var encodeCompleteTimestampMs: Double?
    public var wireSendTimestampMs: Double?
    public var wireReceiveTimestampMs: Double?
    public var decodeCompleteTimestampMs: Double?
    public var presentTimestampMs: Double?
    public var isKeyframe: Bool
    public var encodedByteCount: Int?

    public init(
        frameIndex: UInt64,
        displayID: UInt16 = 0,
        captureTimestampMs: Double? = nil,
        encodeStartTimestampMs: Double? = nil,
        encodeCompleteTimestampMs: Double? = nil,
        wireSendTimestampMs: Double? = nil,
        wireReceiveTimestampMs: Double? = nil,
        decodeCompleteTimestampMs: Double? = nil,
        presentTimestampMs: Double? = nil,
        isKeyframe: Bool = false,
        encodedByteCount: Int? = nil
    ) {
        self.frameIndex = frameIndex
        self.displayID = displayID
        self.captureTimestampMs = captureTimestampMs
        self.encodeStartTimestampMs = encodeStartTimestampMs
        self.encodeCompleteTimestampMs = encodeCompleteTimestampMs
        self.wireSendTimestampMs = wireSendTimestampMs
        self.wireReceiveTimestampMs = wireReceiveTimestampMs
        self.decodeCompleteTimestampMs = decodeCompleteTimestampMs
        self.presentTimestampMs = presentTimestampMs
        self.isKeyframe = isKeyframe
        self.encodedByteCount = encodedByteCount
    }

    /// Time spent encoding (`encodeComplete - (encodeStart ?? capture)`), in milliseconds.
    public var encodeDurationMs: Double? {
        guard let end = encodeCompleteTimestampMs,
              let start = encodeStartTimestampMs ?? captureTimestampMs,
              end >= start else {
            return nil
        }
        return end - start
    }

    /// Time spent in transit on the wire (`wireReceive - wireSend`), in milliseconds.
    public var wireDurationMs: Double? {
        guard let end = wireReceiveTimestampMs,
              let start = wireSendTimestampMs,
              end >= start else {
            return nil
        }
        return end - start
    }

    /// Time spent decoding (`decodeComplete - wireReceive`), in milliseconds.
    public var decodeDurationMs: Double? {
        guard let end = decodeCompleteTimestampMs,
              let start = wireReceiveTimestampMs,
              end >= start else {
            return nil
        }
        return end - start
    }

    /// Time spent queuing for presentation (`present - decodeComplete`), in milliseconds.
    public var presentDurationMs: Double? {
        guard let end = presentTimestampMs,
              let start = decodeCompleteTimestampMs,
              end >= start else {
            return nil
        }
        return end - start
    }

    /// Total glass-to-glass duration (`present - capture`) when both share a clock domain.
    public var endToEndDurationMs: Double? {
        guard let end = presentTimestampMs,
              let start = captureTimestampMs,
              end >= start else {
            return nil
        }
        return end - start
    }
}
