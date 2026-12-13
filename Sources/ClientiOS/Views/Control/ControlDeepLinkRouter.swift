#if os(iOS)
import Foundation
import ScreenSharingRFB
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

    private init() {}

    func submit(_ request: Request) {
        pendingRequest = request
    }

    func consume() -> Request? {
        defer { pendingRequest = nil }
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
                  RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost(parsed.hostname) else {
                return false
            }
            let explicitPort = query["port"].flatMap(UInt16.init)
            submit(.screenSharingEndpoint(
                hostname: parsed.hostname,
                port: (explicitPort ?? 0) > 0 ? explicitPort! : parsed.port,
                username: Self.sanitize(query["user"]),
                displayName: Self.sanitize(query["name"])
            ))
            return true

        case "sync":
            guard let address = Self.sanitize(query["address"]),
                  !address.isEmpty else {
                return false
            }
            submit(.syncAddress(address))
            return true

        case "sleep":
            submit(.sleepComputer(Self.sanitize(query["name"])))
            return true

        case "lock":
            submit(.lockComputer(Self.sanitize(query["name"])))
            return true

        default:
            return false
        }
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

    /// Refreshes Home Screen Quick Actions with up to 4 recent Macs (Screen Sharing + Sync).
    static func updateQuickActions(
        syncHosts: [DiscoveredHostRow],
        screenSharingHosts: [SavedScreenSharingHost]
    ) {
        struct Entry {
            let id: UUID
            let title: String
            let subtitle: String
            let symbol: String
        }

        var entries: [Entry] = []
        for host in syncHosts where host.isSaved || host.isAvailable {
            entries.append(Entry(
                id: host.id,
                title: host.title,
                subtitle: "Vamp Sync",
                symbol: "macwindow.on.rectangle"
            ))
        }
        for host in screenSharingHosts {
            entries.append(Entry(
                id: host.id,
                title: host.displayName,
                subtitle: "Screen Sharing",
                symbol: "display"
            ))
        }

        UIApplication.shared.shortcutItems = entries.prefix(4).map { entry in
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
