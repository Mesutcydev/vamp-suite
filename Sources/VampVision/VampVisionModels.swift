import Foundation
import SharedProtocol

/// Value payload for visionOS spatial `WindowGroup(for: VampVisionWindowTarget.self)` scenes.
/// Each opened Mac application or individual window gets its own floating spatial window.
public struct VampVisionWindowTarget: Codable, Hashable, Sendable, Identifiable {
    public var hostID: UUID
    public var hostName: String
    public var bundleIdentifier: String
    public var applicationName: String
    public var windowID: String?
    public var windowTitle: String?

    public var id: String {
        if let windowID, !windowID.isEmpty {
            return "\(hostID.uuidString):window:\(windowID)"
        }
        return "\(hostID.uuidString):app:\(bundleIdentifier)"
    }

    public var displayTitle: String {
        if let windowTitle, !windowTitle.isEmpty {
            return "\(applicationName) — \(windowTitle)"
        }
        return applicationName
    }

    public var streamTarget: StreamTarget {
        if let windowID, !windowID.isEmpty {
            return .window(windowID)
        }
        return .application(bundleIdentifier)
    }

    public init(
        hostID: UUID,
        hostName: String,
        bundleIdentifier: String,
        applicationName: String,
        windowID: String? = nil,
        windowTitle: String? = nil
    ) {
        self.hostID = hostID
        self.hostName = hostName
        self.bundleIdentifier = bundleIdentifier
        self.applicationName = applicationName
        self.windowID = windowID
        self.windowTitle = windowTitle
    }
}

public enum VampVisionConnectionState: Equatable, Sendable {
    case idle
    case connecting(hostName: String)
    case connected(hostName: String)
    case failed(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    public var statusDescription: String {
        switch self {
        case .idle:
            return "Disconnected"
        case .connecting(let hostName):
            return "Connecting to \(hostName)…"
        case .connected(let hostName):
            return "Connected to \(hostName)"
        case .failed(let message):
            return message
        }
    }
}
