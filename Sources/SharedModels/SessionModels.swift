import Foundation
#if os(macOS)
import CoreGraphics
#endif

public enum StreamQualityPreset: String, CaseIterable, Codable, Hashable, Sendable {
    case performance
    case balanced
    case quality
    case ultra
}

/// How many frames a second the host streams. Capture, encoder and congestion control all ask here.
public enum StreamFrameRate {
    /// The 120 fps switch in Vamp Sync.
    public static let fastDefaultsKey = "host.stream.120fps"

    public static func target(
        for preset: StreamQualityPreset,
        fast: Bool = isFastEnabled,
        throttled: Bool = isThrottled
    ) -> Int {
        switch preset {
        case .performance: return 30
        // A warm Mac or one saving power is moved down to Balanced, which has to be lighter then.
        case .balanced where throttled: return 30
        case .balanced, .quality, .ultra: return fast ? 120 : 60
        }
    }

    public static var isFastEnabled: Bool {
        UserDefaults.standard.bool(forKey: fastDefaultsKey) && hasFastScreen
    }

    public static var isThrottled: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled || ProcessInfo.processInfo.thermalState != .nominal
    }

    /// Whether a connected screen refreshes often enough for 120 fps to show anything new.
    public static var hasFastScreen: Bool {
        #if os(macOS)
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        // "Online" includes a screen that is asleep, as it often is when someone connects.
        CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count)
        return displays.prefix(Int(count)).contains { (CGDisplayCopyDisplayMode($0)?.refreshRate ?? 0) >= 100 }
        #else
        return false
        #endif
    }
}

public enum ConnectionState: String, Codable, Hashable, Sendable {
    case idle
    case discovering
    case signaling
    case connecting
    case connected
    case reconnecting
    case disconnected
    case failed
}

public struct SessionState: Codable, Hashable, Sendable {
    public var id: UUID
    public var hostID: UUID
    public var clientID: UUID?
    public var connectionState: ConnectionState
    public var selectedDisplayID: String?
    public var qualityPreset: StreamQualityPreset
    public var startedAt: Date?
    public var endedAt: Date?

    public init(
        id: UUID = UUID(),
        hostID: UUID,
        clientID: UUID? = nil,
        connectionState: ConnectionState = .idle,
        selectedDisplayID: String? = nil,
        qualityPreset: StreamQualityPreset = .balanced,
        startedAt: Date? = nil,
        endedAt: Date? = nil
    ) {
        self.id = id
        self.hostID = hostID
        self.clientID = clientID
        self.connectionState = connectionState
        self.selectedDisplayID = selectedDisplayID
        self.qualityPreset = qualityPreset
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

public enum PermissionAuthorizationState: String, Codable, Hashable, Sendable {
    case unknown
    case notDetermined
    case denied
    case granted
    case restricted
}

public enum PermissionKind: String, CaseIterable, Codable, Hashable, Sendable {
    case screenRecording
    case accessibility
    case localNetwork
    case microphone
}

public struct PermissionState: Codable, Hashable, Sendable {
    public var kind: PermissionKind
    public var authorizationState: PermissionAuthorizationState
    public var lastCheckedAt: Date?

    public init(
        kind: PermissionKind,
        authorizationState: PermissionAuthorizationState,
        lastCheckedAt: Date? = nil
    ) {
        self.kind = kind
        self.authorizationState = authorizationState
        self.lastCheckedAt = lastCheckedAt
    }
}
