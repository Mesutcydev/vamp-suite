#if os(iOS)
import AppIntents
import Foundation
import SharedModels

/// "Wake my Mac" from Siri or the Shortcuts app — sends a Wake-on-LAN magic packet to a saved
/// host so it's awake by the time you open Vamp Control. Self-contained: it reads the saved hosts and
/// fires the packet without launching the app.
struct WakeMacIntent: AppIntent {
    // Apple rejects App Intent metadata containing reserved platform terms ("Mac") with
    // ITMS-90626, so all the static Siri-facing strings say "computer" instead.
    static var title: LocalizedStringResource = "Wake my computer"
    static var description = IntentDescription("Send a Wake-on-LAN signal to a saved computer.")
    static var openAppWhenRun = false

    @Parameter(title: "Computer name (optional)")
    var hostName: String?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let hosts = Self.savedHosts().filter { ($0.macAddress?.isEmpty == false) }
        guard !hosts.isEmpty else {
            return .result(dialog: "No saved computers with Wake-on-LAN set up yet.")
        }

        let targets: [SavedHost]
        if let name = hostName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            let matches = hosts.filter { $0.displayName.localizedCaseInsensitiveContains(name) }
            guard !matches.isEmpty else {
                return .result(dialog: "Couldn’t find a saved computer named \(name) with Wake-on-LAN set up.")
            }
            targets = matches
        } else {
            targets = hosts
        }

        let wol = WakeOnLANService()
        var woke: [String] = []
        for host in targets {
            guard let mac = host.macAddress else { continue }
            // Wake-on-LAN is L2 LAN broadcast — never send magic packets to a Tailscale address.
            guard !VampDistributionPolicy.isTailnetDestination(host.hostname) else { continue }
            do {
                try await wol.wake(macAddress: mac, targetHost: host.hostname)
                woke.append(host.displayName)
            } catch {
                // Skip failed wake target so Siri does not report a false success.
            }
        }

        guard !woke.isEmpty else {
            return .result(dialog: "Couldn’t wake any computers.")
        }

        return .result(dialog: "Sent a wake signal to \(woke.joined(separator: ", ")).")
    }

    private static func savedHosts() -> [SavedHost] {
        guard let data = UserDefaults.standard.data(forKey: "com.remotedesktop.savedHosts"),
              let hosts = try? JSONDecoder().decode([SavedHost].self, from: data) else { return [] }
        return hosts
    }
}

/// "Open my computer" from Siri, Spotlight, or Shortcuts — launches Vamp Control and
/// connects straight to a saved computer (either Vamp Sync or built-in Screen Sharing).
struct OpenComputerIntent: AppIntent {
    static var title: LocalizedStringResource = "Open my computer"
    static var description = IntentDescription("Open Vamp Control and connect to a saved computer by name.")
    static var openAppWhenRun = true

    @Parameter(title: "Computer name")
    var computerName: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = computerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return .result(dialog: "Opening Vamp Control.")
        }
        #if VAMP_CONTROL_APP
        ControlDeepLinkRouter.shared.submit(.connectByName(trimmed))
        #endif
        return .result(dialog: "Connecting to \(trimmed).")
    }
}

/// "Put my computer to sleep" from Siri, Spotlight, or Shortcuts — connects to a paired
/// computer running Vamp Sync (or uses the active session) and puts it to sleep.
struct SleepComputerIntent: AppIntent {
    static var title: LocalizedStringResource = "Put my computer to sleep"
    static var description = IntentDescription("Put a paired computer running Vamp Sync to sleep.")
    static var openAppWhenRun = true

    @Parameter(title: "Computer name (optional)")
    var computerName: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = computerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (trimmed?.isEmpty == false) ? trimmed : nil
        #if VAMP_CONTROL_APP
        ControlDeepLinkRouter.shared.submit(.sleepComputer(target))
        #endif
        if let target {
            return .result(dialog: "Putting \(target) to sleep.")
        }
        return .result(dialog: "Putting your computer to sleep.")
    }
}

/// "Lock my computer" from Siri, Spotlight, or Shortcuts — locks the screen of a paired computer.
struct LockComputerIntent: AppIntent {
    static var title: LocalizedStringResource = "Lock my computer"
    static var description = IntentDescription("Lock the screen of a paired computer running Vamp Sync.")
    static var openAppWhenRun = true

    @Parameter(title: "Computer name (optional)")
    var computerName: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = computerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (trimmed?.isEmpty == false) ? trimmed : nil
        #if VAMP_CONTROL_APP
        ControlDeepLinkRouter.shared.submit(.lockComputer(target))
        #endif
        if let target {
            return .result(dialog: "Locking \(target).")
        }
        return .result(dialog: "Locking your computer.")
    }
}

/// Exposes the app's intents to Siri / Spotlight / Shortcuts with spoken phrases.
struct VampAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenComputerIntent(),
            phrases: [
                "Open my computer in \(.applicationName)",
                "Connect to my computer with \(.applicationName)",
                "\(.applicationName) open my computer"
            ],
            shortTitle: "Open my computer",
            systemImageName: "display"
        )
        AppShortcut(
            intent: WakeMacIntent(),
            phrases: [
                "Wake my computer with \(.applicationName)",
                "Wake my computer in \(.applicationName)",
                "\(.applicationName) wake my computer"
            ],
            shortTitle: "Wake my computer",
            systemImageName: "power"
        )
        AppShortcut(
            intent: SleepComputerIntent(),
            phrases: [
                "Put my computer to sleep with \(.applicationName)",
                "Sleep my computer in \(.applicationName)",
                "\(.applicationName) put my computer to sleep"
            ],
            shortTitle: "Sleep my computer",
            systemImageName: "moon.zzz"
        )
        AppShortcut(
            intent: LockComputerIntent(),
            phrases: [
                "Lock my computer with \(.applicationName)",
                "Lock my computer in \(.applicationName)",
                "\(.applicationName) lock my computer"
            ],
            shortTitle: "Lock my computer",
            systemImageName: "lock"
        )
    }
}
#endif
