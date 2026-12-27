import Foundation
import os

// MARK: - Frame Latency Stage

/// Discrete pipeline milestones tracked per video frame:
/// `capture -> encode -> wire -> decode -> present`.
public enum FrameLatencyStage: String, Codable, Hashable, Sendable, CaseIterable {
    case capture
    case encode
    case wire
    case decode
    case present
}

// MARK: - Frame Latency Sample

/// Per-frame monotonic timestamps (seconds) across pipeline stages.
public struct FrameLatencySample: Codable, Hashable, Sendable {
    public var sequenceNumber: UInt64
    public var displayID: UInt8
    public var capturedAt: TimeInterval?
    public var encodedAt: TimeInterval?
    public var wireReceivedAt: TimeInterval?
    public var decodedAt: TimeInterval?
    public var presentedAt: TimeInterval?

    public init(
        sequenceNumber: UInt64,
        displayID: UInt8 = 0,
        capturedAt: TimeInterval? = nil,
        encodedAt: TimeInterval? = nil,
        wireReceivedAt: TimeInterval? = nil,
        decodedAt: TimeInterval? = nil,
        presentedAt: TimeInterval? = nil
    ) {
        self.sequenceNumber = sequenceNumber
        self.displayID = displayID
        self.capturedAt = capturedAt
        self.encodedAt = encodedAt
        self.wireReceivedAt = wireReceivedAt
        self.decodedAt = decodedAt
        self.presentedAt = presentedAt
    }

    public var captureToEncodeMs: Double? { Self.deltaMs(from: capturedAt, to: encodedAt) }
    public var encodeToWireMs: Double? { Self.deltaMs(from: encodedAt, to: wireReceivedAt) }
    public var wireToDecodeMs: Double? { Self.deltaMs(from: wireReceivedAt, to: decodedAt) }
    public var decodeToPresentMs: Double? { Self.deltaMs(from: decodedAt, to: presentedAt) }
    public var endToEndMs: Double? { Self.deltaMs(from: capturedAt, to: presentedAt) }

    private static func deltaMs(from start: TimeInterval?, to end: TimeInterval?) -> Double? {
        guard let start, let end, start.isFinite, end.isFinite else { return nil }
        let delta = (end - start) * 1000.0
        guard delta >= 0, delta.isFinite else { return nil }
        return delta
    }
}

// MARK: - Latency Stage Stats & Snapshot

/// Percentile and range summary (in milliseconds) for a pipeline stage transition.
public struct LatencyStageStats: Codable, Hashable, Sendable {
    public var sampleCount: Int
    public var p50Ms: Double
    public var p95Ms: Double
    public var minMs: Double
    public var maxMs: Double
    public var meanMs: Double

    public init(
        sampleCount: Int,
        p50Ms: Double,
        p95Ms: Double,
        minMs: Double,
        maxMs: Double,
        meanMs: Double
    ) {
        self.sampleCount = sampleCount
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.minMs = minMs
        self.maxMs = maxMs
        self.meanMs = meanMs
    }

    public static func computed(from values: [Double]) -> LatencyStageStats? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let count = sorted.count
        let sum = sorted.reduce(0.0, +)
        return LatencyStageStats(
            sampleCount: count,
            p50Ms: percentile(0.50, in: sorted),
            p95Ms: percentile(0.95, in: sorted),
            minMs: sorted.first ?? 0,
            maxMs: sorted.last ?? 0,
            meanMs: sum / Double(count)
        )
    }

    private static func percentile(_ p: Double, in sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        if sorted.count == 1 { return sorted[0] }
        let clamped = max(0.0, min(1.0, p))
        let rank = clamped * Double(sorted.count - 1)
        let lowerIndex = Int(rank.rounded(.down))
        let upperIndex = min(sorted.count - 1, Int(rank.rounded(.up)))
        if lowerIndex == upperIndex {
            return sorted[lowerIndex]
        }
        let fraction = rank - Double(lowerIndex)
        return sorted[lowerIndex] + (sorted[upperIndex] - sorted[lowerIndex]) * fraction
    }
}

/// Point-in-time p50/p95 telemetry snapshot across all pipeline stages.
public struct FrameLatencySnapshot: Codable, Hashable, Sendable {
    public var capturedAt: Date
    public var windowCapacity: Int
    public var totalFramesTracked: UInt64
    public var captureToEncode: LatencyStageStats?
    public var encodeToWire: LatencyStageStats?
    public var wireToDecode: LatencyStageStats?
    public var decodeToPresent: LatencyStageStats?
    public var endToEnd: LatencyStageStats?

    public init(
        capturedAt: Date = Date(),
        windowCapacity: Int,
        totalFramesTracked: UInt64,
        captureToEncode: LatencyStageStats? = nil,
        encodeToWire: LatencyStageStats? = nil,
        wireToDecode: LatencyStageStats? = nil,
        decodeToPresent: LatencyStageStats? = nil,
        endToEnd: LatencyStageStats? = nil
    ) {
        self.capturedAt = capturedAt
        self.windowCapacity = windowCapacity
        self.totalFramesTracked = totalFramesTracked
        self.captureToEncode = captureToEncode
        self.encodeToWire = encodeToWire
        self.wireToDecode = wireToDecode
        self.decodeToPresent = decodeToPresent
        self.endToEnd = endToEnd
    }
}

// MARK: - Frame Latency Tracker

/// Lock-protected, bounded ring-buffer telemetry tracker for stage-by-stage
/// video frame latency (`capture -> encode -> wire -> decode -> present`).
/// Safe to call synchronously from real-time capture, encode, decode, or display threads.
public final class FrameLatencyTracker: Sendable {
    private struct FrameKey: Hashable, Sendable {
        let displayID: UInt8
        let sequenceNumber: UInt64
    }

    private struct RingBuffer: Sendable {
        private var storage: [Double] = []
        private var nextIndex: Int = 0
        let capacity: Int

        init(capacity: Int) {
            self.capacity = max(1, capacity)
            self.storage.reserveCapacity(self.capacity)
        }

        mutating func append(_ value: Double) {
            guard value.isFinite, value >= 0 else { return }
            if storage.count < capacity {
                storage.append(value)
            } else {
                storage[nextIndex] = value
                nextIndex = (nextIndex + 1) % capacity
            }
        }

        var values: [Double] { storage }

        mutating func removeAll() {
            storage.removeAll(keepingCapacity: true)
            nextIndex = 0
        }
    }

    private struct State: Sendable {
        var inFlight: [FrameKey: FrameLatencySample] = [:]
        var insertionOrder: [FrameKey] = []
        var captureToEncode: RingBuffer
        var encodeToWire: RingBuffer
        var wireToDecode: RingBuffer
        var decodeToPresent: RingBuffer
        var endToEnd: RingBuffer
        var totalFramesTracked: UInt64 = 0
        let maxInFlightFrames: Int

        init(windowSize: Int, maxInFlightFrames: Int) {
            self.captureToEncode = RingBuffer(capacity: windowSize)
            self.encodeToWire = RingBuffer(capacity: windowSize)
            self.wireToDecode = RingBuffer(capacity: windowSize)
            self.decodeToPresent = RingBuffer(capacity: windowSize)
            self.endToEnd = RingBuffer(capacity: windowSize)
            self.maxInFlightFrames = max(8, maxInFlightFrames)
        }
    }

    private let windowSize: Int
    private let state: OSAllocatedUnfairLock<State>

    public init(windowSize: Int = 240, maxInFlightFrames: Int = 128) {
        let clampedWindow = max(1, windowSize)
        self.windowSize = clampedWindow
        self.state = OSAllocatedUnfairLock(
            initialState: State(windowSize: clampedWindow, maxInFlightFrames: maxInFlightFrames)
        )
    }

    /// Record a pipeline stage timestamp for `(displayID, sequenceNumber)`.
    /// Defaults to monotonic `ProcessInfo.processInfo.systemUptime`.
    public func recordStage(
        _ stage: FrameLatencyStage,
        sequenceNumber: UInt64,
        displayID: UInt8 = 0,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard timestamp.isFinite else { return }
        let key = FrameKey(displayID: displayID, sequenceNumber: sequenceNumber)

        state.withLock { s in
            var sample: FrameLatencySample
            if let existing = s.inFlight[key] {
                sample = existing
            } else {
                sample = FrameLatencySample(sequenceNumber: sequenceNumber, displayID: displayID)
                s.insertionOrder.append(key)
                s.totalFramesTracked &+= 1
            }

            switch stage {
            case .capture:
                sample.capturedAt = timestamp
            case .encode:
                sample.encodedAt = timestamp
                if let ms = sample.captureToEncodeMs {
                    s.captureToEncode.append(ms)
                }
            case .wire:
                sample.wireReceivedAt = timestamp
                if let ms = sample.encodeToWireMs {
                    s.encodeToWire.append(ms)
                }
            case .decode:
                sample.decodedAt = timestamp
                if let ms = sample.wireToDecodeMs {
                    s.wireToDecode.append(ms)
                }
            case .present:
                sample.presentedAt = timestamp
                if let ms = sample.decodeToPresentMs {
                    s.decodeToPresent.append(ms)
                }
                if let e2e = sample.endToEndMs {
                    s.endToEnd.append(e2e)
                }
            }

            if stage == .present {
                s.inFlight.removeValue(forKey: key)
            } else {
                s.inFlight[key] = sample
            }

            while s.inFlight.count > s.maxInFlightFrames, !s.insertionOrder.isEmpty {
                let oldest = s.insertionOrder.removeFirst()
                s.inFlight.removeValue(forKey: oldest)
            }
            if s.insertionOrder.count > s.maxInFlightFrames * 2 {
                s.insertionOrder.removeAll { s.inFlight[$0] == nil }
            }
        }
    }

    /// Record a completed or partially populated `FrameLatencySample` directly
    /// (e.g., from cross-device timing metadata).
    public func recordSample(_ sample: FrameLatencySample) {
        state.withLock { s in
            s.totalFramesTracked &+= 1
            if let ms = sample.captureToEncodeMs { s.captureToEncode.append(ms) }
            if let ms = sample.encodeToWireMs { s.encodeToWire.append(ms) }
            if let ms = sample.wireToDecodeMs { s.wireToDecode.append(ms) }
            if let ms = sample.decodeToPresentMs { s.decodeToPresent.append(ms) }
            if let ms = sample.endToEndMs { s.endToEnd.append(ms) }
        }
    }

    /// Record explicit stage durations in milliseconds directly (e.g., when host and client
    /// clocks are separate and each side reports its own measured durations).
    public func recordDurations(
        captureToEncodeMs: Double? = nil,
        encodeToWireMs: Double? = nil,
        wireToDecodeMs: Double? = nil,
        decodeToPresentMs: Double? = nil,
        endToEndMs: Double? = nil
    ) {
        state.withLock { s in
            s.totalFramesTracked &+= 1
            if let ms = captureToEncodeMs { s.captureToEncode.append(ms) }
            if let ms = encodeToWireMs { s.encodeToWire.append(ms) }
            if let ms = wireToDecodeMs { s.wireToDecode.append(ms) }
            if let ms = decodeToPresentMs { s.decodeToPresent.append(ms) }
            if let ms = endToEndMs { s.endToEnd.append(ms) }
        }
    }

    /// Compute a thread-safe p50/p95 snapshot of all tracked latency stages.
    public func snapshot(now: Date = Date()) -> FrameLatencySnapshot {
        let raw = state.withLock { s in
            (
                s.totalFramesTracked,
                s.captureToEncode.values,
                s.encodeToWire.values,
                s.wireToDecode.values,
                s.decodeToPresent.values,
                s.endToEnd.values
            )
        }
        return FrameLatencySnapshot(
            capturedAt: now,
            windowCapacity: windowSize,
            totalFramesTracked: raw.0,
            captureToEncode: LatencyStageStats.computed(from: raw.1),
            encodeToWire: LatencyStageStats.computed(from: raw.2),
            wireToDecode: LatencyStageStats.computed(from: raw.3),
            decodeToPresent: LatencyStageStats.computed(from: raw.4),
            endToEnd: LatencyStageStats.computed(from: raw.5)
        )
    }

    /// Clear all accumulated telemetry samples and in-flight frame state.
    public func reset() {
        state.withLock { s in
            s.inFlight.removeAll(keepingCapacity: true)
            s.insertionOrder.removeAll(keepingCapacity: true)
            s.captureToEncode.removeAll()
            s.encodeToWire.removeAll()
            s.wireToDecode.removeAll()
            s.decodeToPresent.removeAll()
            s.endToEnd.removeAll()
            s.totalFramesTracked = 0
        }
    }
}
