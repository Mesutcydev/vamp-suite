#if os(macOS)
import Foundation
import SharedModels

public struct CaptureConfiguration: Sendable, Hashable {
    public var width: Int
    public var height: Int
    public var scaleFactor: Double
    public var minimumFrameInterval: CMTime
    public var queueDepth: Int
    public var pixelFormat: OSType
    public var showsCursor: Bool
    public var presetsUsed: StreamQualityPreset

    public init(
        width: Int,
        height: Int,
        scaleFactor: Double,
        minimumFrameInterval: CMTime,
        queueDepth: Int,
        pixelFormat: OSType,
        showsCursor: Bool,
        presetsUsed: StreamQualityPreset
    ) {
        self.width = width
        self.height = height
        self.scaleFactor = scaleFactor
        self.minimumFrameInterval = minimumFrameInterval
        self.queueDepth = queueDepth
        self.pixelFormat = pixelFormat
        self.showsCursor = showsCursor
        self.presetsUsed = presetsUsed
    }
}

import CoreMedia

extension CaptureConfiguration {
    public static func forPreset(
        _ preset: StreamQualityPreset,
        displayWidth: Int,
        displayHeight: Int,
        scaleFactor: Double,
        allowsHighResolution: Bool,
        minLongEdge: Int = 0
    ) -> CaptureConfiguration {
        // Delegate to the shared scaler so capture dimensions always match the encoder's.
        let scaled = StreamScaling.scaledDimensions(
            preset: preset,
            nativeWidth: displayWidth,
            nativeHeight: displayHeight,
            allowsHighResolution: allowsHighResolution,
            minLongEdge: minLongEdge
        )
        // Derive the backing scale factor from the ratio the scaler applied.
        let scale = displayWidth > 0
            ? scaleFactor * Double(scaled.width) / Double(displayWidth)
            : scaleFactor
        return CaptureConfiguration(
            width: scaled.width,
            height: scaled.height,
            scaleFactor: scale,
            minimumFrameInterval: frameInterval(framesPerSecond: StreamFrameRate.target(for: preset)),
            queueDepth: queueDepth(),
            // Screen content is full-range RGB data. Keep the capture surface full-range
            // so dark UI pixels do not get lifted when the frame crosses the Y'CbCr
            // conversion and VideoToolbox encoder.
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            showsCursor: true,
            presetsUsed: preset
        )
    }

    public var summaryDescription: String {
        let interval = minimumFrameInterval.seconds + Self.captureSlack
        let fpsText = (interval.isFinite && interval > 0) ? "\(Int((1.0 / interval).rounded()))fps" : "auto-fps"
        return "\(width)×\(height) @\(fpsText), \(presetsUsed.rawValue), depth=\(queueDepth)"
    }

    // MARK: - Preset Tuning

    /// ScreenCaptureKit waits about a millisecond longer than asked: on a 144 Hz screen 1/60 gave
    /// 57 fps and 1/120 gave 103.
    private static let captureSlack = 0.001

    static func frameInterval(framesPerSecond: Int) -> CMTime {
        CMTime(seconds: 1 / Double(framesPerSecond) - captureSlack, preferredTimescale: 1_000_000)
    }

    private static func queueDepth() -> Int {
        // This is a live stream, not a recorder. A deep ScreenCaptureKit queue
        // preserves old frames and converts temporary encoder pressure into
        // permanent latency. Three surfaces are enough to absorb scheduling jitter
        // at every preset/frame rate — so depth is intentionally preset-independent
        // (the `preset` parameter was unused and has been dropped). The fourth is the
        // newest frame the encoder bridge keeps for keyframe repair on a still screen.
        4
    }
}
#endif
