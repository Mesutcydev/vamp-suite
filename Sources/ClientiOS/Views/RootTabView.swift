import SwiftUI
import Discovery
import ScreenSharingRFB
import SharedModels

/// A single native home for Sync, built-in Mac Screen Sharing, and Companion. Setup lives beside
/// the empty state, so first launch and everyday use share the same navigation.
struct RootTabView: View {
    enum TabID: Hashable {
        case macs
        case trusted
        case settings
    }

    @ObservedObject var environment: ClientAppEnvironment
    let appLock: AppLockService
    @ObservedObject private var paletteManager = PaletteManager.shared
    @AppStorage(ControlAppearance.storageKey) private var appearance = ControlAppearance.default
    @AppStorage("control.appearance.migrated") private var migratedAppearance = false
    /// One copy each for every tab: Home, Trusted and Settings read the same pairing and Pro state.
    @StateObject private var companion = BeetCodeRemoteSessionViewModel()
    @StateObject private var screenSharing = ScreenSharingLibraryViewModel()
    @StateObject private var usage = DailyStreamingUsage()
    @StateObject private var unlock = StreamingUnlockStore()
    @State private var selectedTab: TabID = .macs

    var body: some View {
        // The system tab bar: Liquid Glass on iOS 26, the standard bar before it.
        tabContainer
            .preferredColorScheme(appearance.colorScheme)
            .tint(ControlDesign.accent)
            .environmentObject(paletteManager)
            .background {
                keyboardShortcutButtons
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .task {
                CrashSafeStartupDiagnostics.mark("root.startup.begin")
                // Legacy session tools share this palette; keep them consistent with Control.
                if paletteManager.selected != .glass { paletteManager.selected = .glass }
                if !migratedAppearance {
                    if UserDefaults.standard.object(forKey: ControlAppearance.storageKey) == nil,
                       let oldLightMode = UserDefaults.standard.object(forKey: "client.ui.whiteMode") as? Bool {
                        appearance = oldLightMode ? .light : .dark
                    }
                    migratedAppearance = true
                }
                screenSharing.start()
                await environment.sharedHostsViewModel.start()
                CrashSafeStartupDiagnostics.mark("root.startup.end")
            }
    }

    private var keyboardShortcutButtons: some View {
        Group {
            Button("Macs") { selectedTab = .macs }
                .keyboardShortcut("1", modifiers: .command)
            Button("Trusted") { selectedTab = .trusted }
                .keyboardShortcut("2", modifiers: .command)
            Button("Settings") { selectedTab = .settings }
                .keyboardShortcut("3", modifiers: .command)
            Button("Add Mac") {
                selectedTab = .macs
                NotificationCenter.default.post(name: .controlRequestAddMac, object: nil)
            }
            .keyboardShortcut("n", modifiers: .command)
            Button("Refresh") {
                NotificationCenter.default.post(name: .controlRequestRefresh, object: nil)
                screenSharing.refresh()
                Task { await environment.sharedHostsViewModel.refresh() }
            }
            .keyboardShortcut("r", modifiers: .command)
        }
    }

    @ViewBuilder
    private var tabContainer: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $selectedTab) {
                Tab("Macs", systemImage: "display", value: TabID.macs) {
                    ControlHomeView(environment: environment, appLock: appLock, companion: companion,
                                    screenSharing: screenSharing, usage: usage, unlock: unlock,
                                    isTabVisible: selectedTab == .macs)
                }
                Tab("Trusted", systemImage: "checkmark.shield", value: TabID.trusted) {
                    ControlTrustedTab(environment: environment, companion: companion, screenSharing: screenSharing)
                }
                .accessibilityIdentifier("control.trusted")
                Tab("Settings", systemImage: "gearshape", value: TabID.settings) {
                    ControlSettingsView(environment: environment, appLock: appLock, companion: companion,
                                        screenSharing: screenSharing, unlock: unlock, usage: usage)
                }
                .accessibilityIdentifier("control.settings")
            }
        } else {
            TabView(selection: $selectedTab) {
                ControlHomeView(environment: environment, appLock: appLock, companion: companion,
                                screenSharing: screenSharing, usage: usage, unlock: unlock,
                                isTabVisible: selectedTab == .macs)
                    .tabItem { Label("Macs", systemImage: "display") }
                    .tag(TabID.macs)
                ControlTrustedTab(environment: environment, companion: companion, screenSharing: screenSharing)
                    .tabItem { Label("Trusted", systemImage: "checkmark.shield") }
                    .accessibilityIdentifier("control.trusted")
                    .tag(TabID.trusted)
                ControlSettingsView(environment: environment, appLock: appLock, companion: companion,
                                    screenSharing: screenSharing, unlock: unlock, usage: usage)
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .accessibilityIdentifier("control.settings")
                    .tag(TabID.settings)
            }
        }
    }

}

extension Notification.Name {
    static let controlRequestAddMac = Notification.Name("control.request.addMac")
    static let controlRequestRefresh = Notification.Name("control.request.refresh")
}

#Preview("RootTabView") {
    RootTabView(
        environment: ClientAppEnvironment.makeDefault(clientName: "Vamp Control"),
        appLock: AppLockService()
    )
}
