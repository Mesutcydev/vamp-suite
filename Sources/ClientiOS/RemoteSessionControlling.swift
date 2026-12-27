import Combine
import Foundation
import SharedModels

/// Identifies the underlying remote transport backing an active session.
enum RemoteTransportKind: String, CaseIterable, Codable, Hashable, Sendable {
    case vampSync
    case screenSharingRFB
    case assistant

    var displayName: String {
        switch self {
        case .vampSync:
            return "Vamp Sync"
        case .screenSharingRFB:
            return "Screen Sharing"
        case .assistant:
            return "Vamp Assistant"
        }
    }
}

/// Immutable snapshot of one active remote session reported by a registered transport.
struct ActiveRemoteSessionSummary: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let transport: RemoteTransportKind
    let hostName: String?
    let isStreamingVideo: Bool
    let isConnectingOrReconnecting: Bool
    let isViewOnly: Bool
    let startedAt: Date?

    var displayLabel: String {
        if let hostName, !hostName.isEmpty {
            return "\(hostName) (\(transport.displayName))"
        }
        return transport.displayName
    }
}

/// Unified control surface implemented by every remote transport coordinator
/// (Vamp Sync / WebRTC, macOS Screen Sharing RFB, and Vamp Assistant).
///
/// Registering with `ActiveTransportRegistry` lets cross-cutting policies
/// (Declared Age Range gate, Daily Streaming Usage cap, View-Only enforcement,
/// macOS menu bar, and Diagnostics) observe and disconnect all transports
/// through one source of truth.
@MainActor
protocol RemoteSessionControlling: AnyObject {
    /// Stable identifier for this transport instance within `ActiveTransportRegistry`.
    var transportID: String { get }
    /// Transport family (Vamp Sync, Screen Sharing RFB, or Assistant).
    var transportKind: RemoteTransportKind { get }
    /// True whenever a connection is active, connecting, or reconnecting.
    var isSessionActive: Bool { get }
    /// True when the transport is actively streaming or holding an active live session
    /// (used by usage metering, idle timer, and menu-bar status).
    var isStreamingActive: Bool { get }
    /// True when the active session is currently View Only.
    var isViewOnlySession: Bool { get }
    /// Human-readable remote host name, if connected or connecting.
    var activeHostDisplayName: String? { get }
    /// Timestamp when the current active session started, if known.
    var activeSessionStartedAt: Date? { get }

    /// Tears down the transport cleanly for the given policy or user reason.
    func disconnectTransport(reason: String) async
}

extension RemoteSessionControlling {
    var transportID: String {
        "\(transportKind.rawValue)-\(ObjectIdentifier(self).hashValue)"
    }
}

/// Central `@MainActor` registry tracking all active remote sessions across
/// Vamp Sync, Screen Sharing (RFB), and Vamp Assistant transports.
@MainActor
final class ActiveTransportRegistry: ObservableObject {
    static let shared = ActiveTransportRegistry()

    private struct WeakControllerEntry {
        let id: String
        let kind: RemoteTransportKind
        weak var controller: (any RemoteSessionControlling)?
    }

    private struct ClosureEntry {
        let id: String
        let kind: RemoteTransportKind
        let snapshotProvider: @MainActor () -> ActiveRemoteSessionSummary?
        let disconnectHandler: @MainActor (String) async -> Void
    }

    @Published private(set) var activeSessions: [ActiveRemoteSessionSummary] = []
    @Published private(set) var hasAnyActiveStream = false
    @Published private(set) var hasAnyActiveSession = false
    @Published private(set) var activeSummary: String?
    @Published private(set) var lastDisconnectReason: String?

    /// Optional hooks for observers (menu bar, diagnostics, usage metering).
    var onTransportRegistered: ((String, RemoteTransportKind) -> Void)?
    var onTransportUnregistered: ((String, RemoteTransportKind) -> Void)?
    var onActiveStateChanged: (([ActiveRemoteSessionSummary]) -> Void)?

    private var controllerEntries: [String: WeakControllerEntry] = [:]
    private var closureEntries: [String: ClosureEntry] = [:]

    init() {}

    /// Registers a `RemoteSessionControlling` transport instance weakly so
    /// registration never creates a retain cycle.
    func register(_ controller: any RemoteSessionControlling) {
        let id = controller.transportID
        let kind = controller.transportKind
        controllerEntries[id] = WeakControllerEntry(id: id, kind: kind, controller: controller)
        onTransportRegistered?(id, kind)
        refresh()
    }

    /// Registers a lightweight closure-backed transport (useful for transports
    /// owned by SwiftUI views or platform-specific bridges).
    func register(
        id: String,
        kind: RemoteTransportKind,
        snapshotProvider: @escaping @MainActor () -> ActiveRemoteSessionSummary?,
        disconnectHandler: @escaping @MainActor (String) async -> Void
    ) {
        closureEntries[id] = ClosureEntry(
            id: id,
            kind: kind,
            snapshotProvider: snapshotProvider,
            disconnectHandler: disconnectHandler
        )
        onTransportRegistered?(id, kind)
        refresh()
    }

    func unregister(_ controller: any RemoteSessionControlling) {
        unregister(id: controller.transportID)
    }

    func unregister(id: String) {
        var removedKind: RemoteTransportKind?
        if let removed = controllerEntries.removeValue(forKey: id) {
            removedKind = removed.kind
        }
        if let removed = closureEntries.removeValue(forKey: id) {
            removedKind = removedKind ?? removed.kind
        }
        if let removedKind {
            onTransportUnregistered?(id, removedKind)
        }
        refresh()
    }

    /// Recomputes published state from all registered transports and prunes
    /// any weakly-referenced controllers that have been deallocated.
    func refresh() {
        var expired: [(String, RemoteTransportKind)] = []
        var summaries: [ActiveRemoteSessionSummary] = []

        for (id, entry) in controllerEntries {
            guard let controller = entry.controller else {
                expired.append((id, entry.kind))
                continue
            }
            if controller.isSessionActive || controller.isStreamingActive {
                summaries.append(ActiveRemoteSessionSummary(
                    id: id,
                    transport: controller.transportKind,
                    hostName: controller.activeHostDisplayName,
                    isStreamingVideo: controller.isStreamingActive,
                    isConnectingOrReconnecting: controller.isSessionActive && !controller.isStreamingActive,
                    isViewOnly: controller.isViewOnlySession,
                    startedAt: controller.activeSessionStartedAt
                ))
            }
        }

        for (id, kind) in expired {
            controllerEntries.removeValue(forKey: id)
            onTransportUnregistered?(id, kind)
        }

        for entry in closureEntries.values {
            if let summary = entry.snapshotProvider() {
                summaries.append(summary)
            }
        }

        summaries.sort { lhs, rhs in
            if lhs.isStreamingVideo != rhs.isStreamingVideo {
                return lhs.isStreamingVideo && !rhs.isStreamingVideo
            }
            return lhs.displayLabel.localizedCaseInsensitiveCompare(rhs.displayLabel) == .orderedAscending
        }

        let nextHasStream = summaries.contains(where: { $0.isStreamingVideo || $0.isConnectingOrReconnecting })
        let nextHasSession = !summaries.isEmpty
        let nextSummary = Self.formatSummary(for: summaries)

        let changed = activeSessions != summaries
        if changed {
            activeSessions = summaries
        }
        if hasAnyActiveStream != nextHasStream {
            hasAnyActiveStream = nextHasStream
        }
        if hasAnyActiveSession != nextHasSession {
            hasAnyActiveSession = nextHasSession
        }
        if activeSummary != nextSummary {
            activeSummary = nextSummary
        }
        if changed {
            onActiveStateChanged?(summaries)
        }
    }

    /// Disconnects every registered transport (active or reconnecting) cleanly.
    func disconnectAll(reason: String) async {
        lastDisconnectReason = reason
        let controllers = controllerEntries.values.compactMap(\.controller)
        let closures = Array(closureEntries.values)

        for controller in controllers {
            await controller.disconnectTransport(reason: reason)
        }
        for entry in closures {
            await entry.disconnectHandler(reason)
        }
        refresh()
    }

    func sessions(for kind: RemoteTransportKind) -> [ActiveRemoteSessionSummary] {
        activeSessions.filter { $0.transport == kind }
    }

    /// True if all active sessions are currently view-only (or no sessions are active).
    var areAllActiveSessionsViewOnly: Bool {
        activeSessions.allSatisfy(\.isViewOnly)
    }

    private static func formatSummary(for sessions: [ActiveRemoteSessionSummary]) -> String? {
        guard !sessions.isEmpty else { return nil }
        if sessions.count == 1, let only = sessions.first {
            if only.isConnectingOrReconnecting {
                return "Connecting to \(only.displayLabel)"
            }
            return "Connected to \(only.displayLabel)"
        }
        let streamingCount = sessions.filter(\.isStreamingVideo).count
        if streamingCount == sessions.count {
            return "\(sessions.count) active remote sessions"
        }
        return "\(streamingCount) active, \(sessions.count - streamingCount) connecting"
    }
}
