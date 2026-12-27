#if os(iOS)
import Foundation
import ScreenSharingRFB
import SharedModels
import UIKit

/// Routes Home Screen Quick Actions, Siri / Shortcuts `OpenComputerIntent`, and `vampcontrol://`
/// URLs into `ControlHomeView` without bypassing Face ID App Lock.
@MainActor
final class ControlDeepLinkRouter: ObservableObject {
    static let shared = ControlDeepLinkRouter()

    enum Request: Equatable {
        case openActiveSession
        case connectByID(UUID)
        case connectByName(String)
        case screenSharingEndpoint(hostname: String, port: UInt16, username: String?, displayName: String?)
        case syncAddress(String)
        case sleepComputer(String?)
        case lockComputer(String?)
    }

    @Published private(set) var pendingRequest: Request?
    @Published private(set) var pendingRequiresConfirmation = false
    private var deferredColdLaunchRequest: Request?
    private var deferredRequiresConfirmation = false
    private(set) var isStoreReady = false

    private init() {}

    func submit(_ request: Request, requiresConfirmation: Bool = false) {
        if !isStoreReady, case .connectByID = request {
            deferredColdLaunchRequest = request
            deferredRequiresConfirmation = requiresConfirmation
            return
        }
        pendingRequiresConfirmation = requiresConfirmation
        pendingRequest = request
    }

    /// Releases any cold-launch Quick Action once `HostsListViewModel` / `ScreenSharingLibraryViewModel`
    /// have finished loading saved computers.
    func markStoreReady() {
        isStoreReady = true
        if let deferred = deferredColdLaunchRequest {
            deferredColdLaunchRequest = nil
            let needsConfirm = deferredRequiresConfirmation
            deferredRequiresConfirmation = false
            pendingRequiresConfirmation = needsConfirm
            pendingRequest = deferred
        }
    }

    func consume() -> Request? {
        defer {
            pendingRequest = nil
            pendingRequiresConfirmation = false
        }
        return pendingRequest
    }

    /// Parses `vampcontrol://` deep links:
    /// - `vampcontrol://connect?id=<uuid>` or `vampcontrol://connect?name=<computer>`
    /// - `vampcontrol://screensharing?host=<host>&port=<port>&user=<user>&name=<name>`
    /// - `vampcontrol://sync?address=<host:port>`
    @discardableResult
    func handleURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "vampcontrol",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        let action = (components.host ?? "").lowercased()
        let query = Dictionary(
            (components.queryItems ?? []).compactMap { item in
                item.value.map { (item.name.lowercased(), $0) }
            },
            uniquingKeysWith: { _, latest in latest }
        )

        switch action {
        case "session":
            submit(.openActiveSession)
            return true

        case "connect":
            if let idStr = query["id"], let uuid = UUID(uuidString: idStr) {
                submit(.connectByID(uuid))
                return true
            }
            if let name = Self.sanitize(query["name"]), !name.isEmpty {
                submit(.connectByName(name))
                return true
            }
            return false

        case "screensharing", "vnc":
            guard let rawHost = Self.sanitize(query["host"]),
                  !rawHost.isEmpty,
                  let parsed = SavedScreenSharingHost.parseAddress(rawHost),
                  Self.isAllowedPrivateOrTailnetHost(parsed.hostname) else {
                return false
            }
            let finalPort: UInt16
            if let rawPort = query["port"] {
                guard let parsedPort = Self.parseStrictPort(rawPort) else { return false }
                finalPort = parsedPort
            } else {
                finalPort = parsed.port
            }
            submit(.screenSharingEndpoint(
                hostname: parsed.hostname,
                port: finalPort,
                username: Self.sanitize(query["user"]),
                displayName: Self.sanitize(query["name"])
            ))
            return true

        case "sync":
            guard let rawAddress = Self.sanitize(query["address"]),
                  !rawAddress.isEmpty else {
                return false
            }
            guard let (host, port) = Self.parseSyncAddress(rawAddress),
                  Self.isAllowedPrivateOrTailnetHost(host) else {
                return false
            }
            let normalized = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]:\(port)" : "\(host):\(port)"
            // URL-originated Sync connections always require explicit user confirmation.
            submit(.syncAddress(normalized), requiresConfirmation: true)
            return true

        case "sleep":
            // Power/security actions from URLs always require explicit confirmation.
            submit(.sleepComputer(Self.sanitize(query["name"])), requiresConfirmation: true)
            return true

        case "lock":
            submit(.lockComputer(Self.sanitize(query["name"])), requiresConfirmation: true)
            return true

        default:
            return false
        }
    }

    private static func parseStrictPort(_ raw: String) -> UInt16? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = UInt16(trimmed),
              value > 0 else {
            return nil
        }
        return value
    }

    private static func parseSyncAddress(_ raw: String) -> (host: String, port: UInt16)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            guard !host.isEmpty else { return nil }
            let remainder = trimmed[trimmed.index(after: close)...]
            if remainder.isEmpty {
                return (host, 9471)
            }
            guard remainder.hasPrefix(":"),
                  let port = parseStrictPort(String(remainder.dropFirst())) else {
                return nil
            }
            return (host, port)
        }
        if let colon = trimmed.lastIndex(of: ":") {
            let before = String(trimmed[..<colon])
            // Multiple colons without brackets => bare IPv6 literal with default port.
            if before.contains(":") {
                return (trimmed, 9471)
            }
            let after = String(trimmed[trimmed.index(after: colon)...])
            guard !before.isEmpty, let port = parseStrictPort(after) else { return nil }
            return (before, port)
        }
        return (trimmed, 9471)
    }

    private static func isAllowedPrivateOrTailnetHost(_ host: String) -> Bool {
        RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost(host)
            || VampDistributionPolicy.isTailscaleHost(host)
            || VampDistributionPolicy.isTailnetDestination(host)
    }

    private static func sanitize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars
            .filter { $0.value >= 0x20 && $0.value != 0x7F }
        let result = String(String.UnicodeScalarView(cleaned)).prefix(255)
        return result.isEmpty ? nil : String(result)
    }

    /// Handles tapping a Home Screen Quick Action item.
    @discardableResult
    func handleShortcutItem(_ item: UIApplicationShortcutItem) -> Bool {
        guard item.type == Self.quickActionType,
              let idString = item.userInfo?["hostID"] as? String,
              let uuid = UUID(uuidString: idString) else {
            return false
        }
        submit(.connectByID(uuid))
        return true
    }

    static let quickActionType = "com.mesutcy.remotedesktop.ios.connectMac"

    /// Refreshes Home Screen Quick Actions with up to 4 recent Macs across both Sync and Screen Sharing,
    /// ranked by `lastConnected` (falling back to availability/lastSeen).
    static func updateQuickActions(
        syncHosts: [DiscoveredHostRow],
        screenSharingHosts: [SavedScreenSharingHost],
        syncLastConnected: [UUID: Date] = [:]
    ) {
        struct Entry {
            let id: UUID
            let title: String
            let subtitle: String
            let symbol: String
            let recency: Date
            let isAvailable: Bool
        }

        var entries: [Entry] = []
        for host in syncHosts where host.isSaved || host.isAvailable {
            let recency = syncLastConnected[host.id] ?? (host.isSaved ? host.lastSeen : .distantPast)
            entries.append(Entry(
                id: host.id,
                title: host.title,
                subtitle: "Vamp Sync",
                symbol: "macwindow.on.rectangle",
                recency: recency,
                isAvailable: host.isAvailable
            ))
        }
        for host in screenSharingHosts {
            entries.append(Entry(
                id: host.id,
                title: host.displayName,
                subtitle: "Screen Sharing",
                symbol: "display",
                recency: host.lastConnected ?? .distantPast,
                isAvailable: false
            ))
        }

        let sorted = entries.sorted { lhs, rhs in
            if lhs.recency != rhs.recency {
                return lhs.recency > rhs.recency
            }
            if lhs.isAvailable != rhs.isAvailable {
                return lhs.isAvailable
            }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }

        UIApplication.shared.shortcutItems = sorted.prefix(4).map { entry in
            UIApplicationShortcutItem(
                type: quickActionType,
                localizedTitle: entry.title,
                localizedSubtitle: entry.subtitle,
                icon: UIApplicationShortcutIcon(systemImageName: entry.symbol),
                userInfo: ["hostID": entry.id.uuidString as NSSecureCoding]
            )
        }
    }
}

/// Captures Home Screen Quick Actions on cold launch and warm resume.
final class ControlAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let shortcutItem = options.shortcutItem {
            Task { @MainActor in
                ControlDeepLinkRouter.shared.handleShortcutItem(shortcutItem)
            }
        }
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = ControlSceneDelegate.self
        return config
    }
}

final class ControlSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor in
            let handled = ControlDeepLinkRouter.shared.handleShortcutItem(shortcutItem)
            completionHandler(handled)
        }
    }
}
#endif
