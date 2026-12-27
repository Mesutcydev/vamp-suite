#if os(macOS)
import CaptureEngine
import CoreMedia
import Diagnostics
import EncodeEngine
import os

final class EncoderCaptureFrameBridge: CaptureFrameReceiver, @unchecked Sendable {
    private let encoder: VideoToolboxEncoder
    private let logger = Logger(subsystem: "com.remotedesktop.host", category: "EncoderBridge")
    private let lock = NSLock()
    private let encodeQueue = DispatchQueue(
        label: "com.remotedesktop.host.capture-encode",
        qos: .userInteractive
    )
    private var pendingFrame: (CMSampleBuffer, String)?
    /// The newest frame handed to the encoder, for `resendLastFrame()`. A still screen produces
    /// no new one. Cleared whenever capture stops, so it can never show an earlier target.
    private var lastFrame: (CMSampleBuffer, String)?
    private var drainScheduled = false
    private var coalescedFrames: UInt64 = 0
    var sampleBufferMirroringHandler: (@Sendable (CMSampleBuffer, String) -> Void)?
    /// Bytes waiting in the video send queue. While it is deep, the newest frame waits here.
    var queuedVideoBytes: (@Sendable () -> UInt64)?
    /// Optional latency telemetry tracker; records `.capture` before handing frames to the encoder.
    var frameLatencyTracker: FrameLatencyTracker?

    init(encoder: VideoToolboxEncoder) {
        self.encoder = encoder
    }

    func didCaptureFrame(_ sampleBuffer: CMSampleBuffer, displayID: String) {
        sampleBufferMirroringHandler?(sampleBuffer, displayID)
        guard encoder.isEncoding else { return }

        let shouldSchedule = lock.withLock { () -> Bool in
            if pendingFrame != nil {
                coalescedFrames &+= 1
            }
            pendingFrame = (sampleBuffer, displayID)
            guard !drainScheduled else { return false }
            drainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        encodeQueue.async { [weak self] in
            self?.drainLatestFrames()
        }
    }

    func captureDidStop() {
        lock.withLock {
            pendingFrame = nil
            lastFrame = nil
        }
    }

    /// Encodes the newest frame once more. A forced keyframe otherwise waits for the next
    /// screen change, which leaves a stale picture on the client while the screen is still.
    func resendLastFrame() {
        let shouldSchedule = lock.withLock { () -> Bool in
            guard pendingFrame == nil, let (frame, displayID) = lastFrame else { return false }
            // The encoder needs rising timestamps. One millisecond stays below the next capture.
            let timing = CMSampleTimingInfo(
                duration: CMSampleBufferGetDuration(frame),
                presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(frame)
                    + CMTime(value: 1, timescale: 1000),
                decodeTimeStamp: .invalid
            )
            guard let copy = try? CMSampleBuffer(copying: frame, withNewTiming: [timing]) else { return false }
            pendingFrame = (copy, displayID)
            guard !drainScheduled else { return false }
            drainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        encodeQueue.async { [weak self] in
            self?.drainLatestFrames()
        }
    }

    private func drainLatestFrames() {
        while true {
            let hasPending = lock.withLock { () -> Bool in
                if pendingFrame == nil {
                    drainScheduled = false
                    return false
                }
                return true
            }
            guard hasPending else { return }

            // Keep the newest frame rather than dropping it: the screen may go still right
            // after, and no later capture would replace a stale picture on the client.
            if encoder.isEncoding, let queuedVideoBytes,
               AdaptiveStreamingController.shouldHoldCapture(
                   bufferedBytes: queuedVideoBytes(),
                   bitrate: encoder.encoderDiagnostics.configuredBitrate ?? 0
               ) {
                encodeQueue.asyncAfter(deadline: .now() + .milliseconds(15)) { [weak self] in
                    self?.drainLatestFrames()
                }
                return
            }
            let next = lock.withLock { () -> (CMSampleBuffer, String)? in
                guard let pendingFrame else {
                    drainScheduled = false
                    return nil
                }
                self.pendingFrame = nil
                lastFrame = pendingFrame
                return pendingFrame
            }
            guard let (sampleBuffer, _) = next else { return }
            guard encoder.isEncoding else { continue }
            if let tracker = frameLatencyTracker {
                let seq = encoder.encoderDiagnostics.encodedFrames
                tracker.recordStage(.capture, sequenceNumber: seq, displayID: 0)
            }
            do {
                try encoder.encodeSampleBuffer(sampleBuffer)
            } catch {
                logger.error("Bridge encode error: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
#endif
