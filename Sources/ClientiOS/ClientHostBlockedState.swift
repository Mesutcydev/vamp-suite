import Foundation
import SharedModels
import SharedProtocol
import SharedUtilities

struct ClientHostBlockedState: Equatable {
    var title: String
    var message: String
    var blockedPermissions: [PermissionState]

    init(terminalOnlyHostNamed name: String) {
        self.title = "Terminal-only host"
        self.message = "\(name) is running Vamp Terminal Host. It provides terminal tabs, not screen sharing or remote control. Open Vamp Terminal for terminal access, or run Vamp Sync on the Mac for this client."
        self.blockedPermissions = []
    }

    init(message: PermissionBlockedMessage) {
        self.blockedPermissions = message.blockedPermissions
        if message.reason == .terminalOnlyHost {
            self.title = "Use Vamp Terminal"
            self.message = "This Mac is running Vamp Terminal Host. It supports terminal tabs only. Open Vamp Terminal for the session, or start Vamp Sync on the Mac to use screen sharing and remote control."
            return
        }

        self.title = "Host Permissions Needed"
        if message.reason == .captureFailure {
            // macOS delivered no video frames — an app/OS capture issue on the
            // Mac, not a permission problem. Permission guidance would send the
            // operator hunting through System Settings for nothing.
            self.title = "Streaming Failed on the Mac"
            self.message = "Vamp Sync started the screen capture but macOS delivered no video frames. Try again; if it keeps failing, quit and reopen Vamp Sync on the Mac (or restart the Mac). Screen Recording permission is granted — this is not a permissions issue."
            return
        }
        let names = message.blockedPermissions
            .map { $0.kind.clientTitle }
            .joined(separator: ", ")
        // The host sends an empty list pre-authentication (it won't reveal which permissions it lacks
        // to an unauthenticated client) and on a generic pipeline-start failure — so don't render
        // "approval for  before…" with a blank. Give actionable guidance instead.
        if names.isEmpty {
            self.title = "Screen Not Available"
            self.message = "Vamp Sync can’t share that screen right now. If the computer is locked, unlock it and try again. On a Mac, also open Vamp Sync and check that Screen Recording (and Accessibility for control) is allowed. macOS can reset these after an update."
        } else {
            self.message = "Vamp Sync needs approval for \(names) before streaming or control can start."
        }
    }
}

/// Which app to update when this app and Vamp Sync speak different protocol versions.
/// Only shown when a connection has failed: different versions normally work together.
enum ClientUpdateGuidance {
    static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Vamp Control"
    }

    /// Nil when both sides are on the same version, or the Mac never said which it is on.
    static func message(
        hostVersion: Int?,
        hostName: String,
        appVersion: Int = RemoteDesktopConstants.protocolVersion,
        appName: String = ClientUpdateGuidance.appName
    ) -> String? {
        guard let hostVersion, hostVersion != appVersion else { return nil }
        if hostVersion < appVersion {
            return String(localized: "Update Vamp Sync on \(hostName). It’s older than \(appName) on this device, and they couldn’t connect. On the Mac, open Vamp Sync from the menu bar and check for updates, then try again.")
        }
        return String(localized: "Update \(appName) on this device. It’s older than Vamp Sync on \(hostName), and they couldn’t connect. Install the latest version, then try again.")
    }
}

private extension PermissionKind {
    var clientTitle: String {
        switch self {
        case .screenRecording:
            return "Screen Recording"
        case .accessibility:
            return "Accessibility"
        case .localNetwork:
            return "Local Network"
        case .microphone:
            return "Microphone"
        }
    }
}
