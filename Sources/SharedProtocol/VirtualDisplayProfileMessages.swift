import Foundation

/// Standard aspect-ratio and HiDPI virtual display presets matching common client devices.
public enum VirtualDisplayProfilePreset: String, CaseIterable, Codable, Hashable, Sendable {
    /// iPad 4:3 HiDPI (2048×1536 @ 2x, 1024×768 logical).
    case iPad4x3
    /// iPad 3:2 HiDPI (2400×1600 @ 2x, 1200×800 logical).
    case iPad3x2
    /// Standard iPhone landscape HiDPI (2560×1180 @ 2x).
    case iPhone
    /// Folding iPhone Duo inner display HiDPI (2208×1840 @ 2x).
    case iPhoneDuo
    /// Standard 16:9 4K UHD HiDPI (3840×2160 @ 2x, 1920×1080 logical).
    case widescreen16x9
    /// MacBook 16:10 Retina HiDPI (2880×1800 @ 2x, 1440×900 logical).
    case laptop16x10
    /// Ultrawide 21:9 HiDPI (3840×1600 @ 2x, 1920×800 logical; stays inside 4K decoder budget).
    case ultrawideHiDPI
    /// Caller-specified explicit pixel dimensions and scale factor.
    case custom

    public var defaultPixelWidth: Int {
        switch self {
        case .iPad4x3: return 2048
        case .iPad3x2: return 2400
        case .iPhone: return 2560
        case .iPhoneDuo: return 2208
        case .widescreen16x9: return 3840
        case .laptop16x10: return 2880
        case .ultrawideHiDPI: return 3840
        case .custom: return 1920
        }
    }

    public var defaultPixelHeight: Int {
        switch self {
        case .iPad4x3: return 1536
        case .iPad3x2: return 1600
        case .iPhone: return 1180
        case .iPhoneDuo: return 1840
        case .widescreen16x9: return 2160
        case .laptop16x10: return 1800
        case .ultrawideHiDPI: return 1600
        case .custom: return 1080
        }
    }

    public var defaultScaleFactor: Double {
        switch self {
        case .iPad4x3, .iPad3x2, .iPhone, .iPhoneDuo, .widescreen16x9, .laptop16x10, .ultrawideHiDPI:
            return 2.0
        case .custom:
            return 2.0
        }
    }

    public var defaultRefreshRate: Double {
        60.0
    }

    public var displayName: String {
        switch self {
        case .iPad4x3: return "iPad (4:3 HiDPI)"
        case .iPad3x2: return "iPad (3:2 HiDPI)"
        case .iPhone: return "iPhone (HiDPI)"
        case .iPhoneDuo: return "iPhone Duo (HiDPI)"
        case .widescreen16x9: return "16:9 (4K HiDPI)"
        case .laptop16x10: return "16:10 (Retina HiDPI)"
        case .ultrawideHiDPI: return "Ultrawide (21:9 HiDPI)"
        case .custom: return "Custom"
        }
    }
}

/// Client → host additive request to create or reconfigure a virtual display matching the
/// client's preferred aspect ratio, HiDPI scale factor, and refresh rate.
/// Only sent when both peers negotiate `supportsVirtualDisplayProfiles`.
public struct VirtualDisplayProfileRequest: Codable, Hashable, Sendable {
    public static let minPixelDimension = 320
    public static let maxPixelDimension = 5120
    public static let minScaleFactor: Double = 1.0
    public static let maxScaleFactor: Double = 3.0
    public static let minRefreshRate: Double = 24.0
    public static let maxRefreshRate: Double = 120.0

    public var requestID: UUID
    public var sessionID: UUID
    public var preset: VirtualDisplayProfilePreset
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var scaleFactor: Double
    public var refreshRate: Double
    public var hiDPI: Bool
    public var requestedAt: Date

    public init(
        requestID: UUID = UUID(),
        sessionID: UUID,
        preset: VirtualDisplayProfilePreset,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        scaleFactor: Double? = nil,
        refreshRate: Double? = nil,
        hiDPI: Bool = true,
        requestedAt: Date = Date()
    ) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.preset = preset
        self.pixelWidth = pixelWidth ?? preset.defaultPixelWidth
        self.pixelHeight = pixelHeight ?? preset.defaultPixelHeight
        self.scaleFactor = scaleFactor ?? preset.defaultScaleFactor
        self.refreshRate = refreshRate ?? preset.defaultRefreshRate
        self.hiDPI = hiDPI
        self.requestedAt = requestedAt
    }

    /// Logical width in points (`pixelWidth / scaleFactor`).
    public var logicalWidth: Double {
        scaleFactor > 0 ? Double(pixelWidth) / scaleFactor : Double(pixelWidth)
    }

    /// Logical height in points (`pixelHeight / scaleFactor`).
    public var logicalHeight: Double {
        scaleFactor > 0 ? Double(pixelHeight) / scaleFactor : Double(pixelHeight)
    }

    /// True if dimensions, scale factor, and refresh rate are finite and inside safe bounds.
    public var isValid: Bool {
        (Self.minPixelDimension...Self.maxPixelDimension).contains(pixelWidth)
            && (Self.minPixelDimension...Self.maxPixelDimension).contains(pixelHeight)
            && scaleFactor.isFinite
            && (Self.minScaleFactor...Self.maxScaleFactor).contains(scaleFactor)
            && refreshRate.isFinite
            && (Self.minRefreshRate...Self.maxRefreshRate).contains(refreshRate)
    }

    /// Returns a copy clamped into safe bounds with even pixel dimensions for 4:2:0 encoders.
    public var sanitized: VirtualDisplayProfileRequest {
        let clampedW = min(max(pixelWidth, Self.minPixelDimension), Self.maxPixelDimension)
        let clampedH = min(max(pixelHeight, Self.minPixelDimension), Self.maxPixelDimension)
        let evenW = max((clampedW / 2) * 2, Self.minPixelDimension)
        let evenH = max((clampedH / 2) * 2, Self.minPixelDimension)
        let clampedScale = scaleFactor.isFinite
            ? min(max(scaleFactor, Self.minScaleFactor), Self.maxScaleFactor)
            : preset.defaultScaleFactor
        let clampedHz = refreshRate.isFinite
            ? min(max(refreshRate, Self.minRefreshRate), Self.maxRefreshRate)
            : preset.defaultRefreshRate
        return VirtualDisplayProfileRequest(
            requestID: requestID,
            sessionID: sessionID,
            preset: preset,
            pixelWidth: evenW,
            pixelHeight: evenH,
            scaleFactor: clampedScale,
            refreshRate: clampedHz,
            hiDPI: hiDPI,
            requestedAt: requestedAt
        )
    }
}

/// Host → client outcome of a `VirtualDisplayProfileRequest`.
public struct VirtualDisplayProfileResult: Codable, Hashable, Sendable {
    public var requestID: UUID
    public var sessionID: UUID
    public var accepted: Bool
    public var displayID: String?
    public var appliedPixelWidth: Int?
    public var appliedPixelHeight: Int?
    public var appliedScaleFactor: Double?
    public var reason: String?
    public var completedAt: Date

    public init(
        requestID: UUID,
        sessionID: UUID,
        accepted: Bool,
        displayID: String? = nil,
        appliedPixelWidth: Int? = nil,
        appliedPixelHeight: Int? = nil,
        appliedScaleFactor: Double? = nil,
        reason: String? = nil,
        completedAt: Date = Date()
    ) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.accepted = accepted
        self.displayID = displayID
        self.appliedPixelWidth = appliedPixelWidth
        self.appliedPixelHeight = appliedPixelHeight
        self.appliedScaleFactor = appliedScaleFactor
        self.reason = reason
        self.completedAt = completedAt
    }
}
