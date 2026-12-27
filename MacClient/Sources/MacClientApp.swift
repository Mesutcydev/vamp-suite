import AppKit
import SwiftUI
import SharedModels
import SharedUI
import SharedUtilities

/// Whether the optional menu-bar status item is shown.
///
/// This used to be an either/or: "Window Toolbar" **or** "Menu Bar Item". That
/// framing was a trap — choosing the menu bar removed the session toolbar
/// entirely and left a two-item menu, so display sizing, clipboard, screenshot,
/// file transfer, terminal, Screen AI, audio, view-only and stats all silently
/// disappeared. The toolbar is now always present and the menu bar item is a
/// supplement. The storage key and values are unchanged so anyone who had
/// picked "Menu Bar Item" keeps their status item.
enum MacMenuBarPreference {
    static let storageKey = "client.connectionControls.presentation"
    static let enabledValue = "menuBarItem"
    static let disabledValue = "floatingPill"

    static func isEnabled(_ storedValue: String) -> Bool {
        storedValue == enabledValue
    }

    static func storedValue(enabled: Bool) -> String {
        enabled ? enabledValue : disabledValue
    }
}

final class MacClientAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        // Ensure local cursor visibility is never left hidden across app termination.
        NSCursor.setHiddenUntilMouseMoves(false)
        MacSystemShortcutTap.shared.stop()
    }
}

@main
struct MacClientApp: App {
    @NSApplicationDelegateAdaptor(MacClientAppDelegate.self) private var appDelegate
    @StateObject private var environment = MacClientEnvironmentFactory.make()
    @StateObject private var assistant = MacAssistantSession()
    @StateObject private var screenSharing = MacScreenSharingSessionModel()
    @StateObject private var menuBarController = MacMenuBarController()
    @StateObject private var usage = DailyStreamingUsage()
    @StateObject private var unlock = StreamingUnlockStore()
    @StateObject private var ageGate = DeclaredAgeRangeGateModel()
    @AppStorage(MacMenuBarPreference.storageKey)
    private var menuBarPreference = MacMenuBarPreference.disabledValue
    @AppStorage(MacAppearanceTheme.storageKey)
    private var appearanceThemeRaw = MacAppearanceTheme.system.rawValue

    init() {
        // Migrate a previous file-transfer opt-out before SwiftUI constructs
        // Settings views backed by the new shared preference key.
        ClientFileTransferPreference.migrateLegacySettings()
    }

    private static var versionString: String {
        "Version " + ((Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "")
    }

    var body: some Scene {
        Window("Vamp Control", id: "main") {
            #if DEBUG
            if Bundle.main.object(forInfoDictionaryKey: "VampUXAudit") as? Bool == true {
                MacSessionUXPreview()
            } else {
                clientWindow
            }
            #else
            clientWindow
            #endif
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .windowResizability(.contentMinSize)
        .defaultSize(width: 860, height: 600)
        .commands {
            CommandGroup(after: .newItem) {
                MacNewWindowCommand()
            }
            CommandMenu("Session") {
                MacRefreshCommand(environment: environment)
                Divider()
                MacSessionActionCommands()
                Divider()
                MacDisconnectCommand(environment: environment)
            }
            CommandGroup(after: .toolbar) { MacDisplayModeCommands() }
            CommandGroup(after: .appInfo) { MacUpdateCommands() }
            CommandGroup(replacing: .help) {
                Link("Vamp Control Help", destination: VampProductLinks.support)
                Link("Privacy Policy", destination: VampProductLinks.privacy)
            }
        }

        WindowGroup("Vamp Control", for: MacSessionWindowTarget.self) { $target in
            MacDetachedSessionWindowView(
                target: target,
                environment: environment,
                usage: usage,
                unlock: unlock,
                ageGate: ageGate
            )
            .frame(minWidth: 760, minHeight: 480)
            .preferredColorScheme(MacAppearanceTheme(rawValue: appearanceThemeRaw)?.preferredColorScheme)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .windowResizability(.contentMinSize)
        .defaultSize(width: 960, height: 640)

        Settings {
            MacSettingsScreen(
                environment: environment,
                usage: usage,
                unlock: unlock,
                ageGate: ageGate
            )
        }
    }

    private var clientWindow: some View {
        MacShellView(
            environment: environment,
            assistant: assistant,
            screenSharing: screenSharing,
            usage: usage,
            unlock: unlock
        )
        .frame(minWidth: 760, minHeight: 480)
        .task {
            menuBarController.configure(
                environment: environment,
                assistant: assistant,
                screenSharing: screenSharing
            )
            menuBarController.setGateBlocked(ageGate.isGateActive)
            menuBarController.setEnabled(MacMenuBarPreference.isEnabled(menuBarPreference))
        }
        .onChange(of: menuBarPreference) { newValue in
            menuBarController.setEnabled(MacMenuBarPreference.isEnabled(newValue))
        }
        .onChange(of: ageGate.isGateActive) { blocked in
            menuBarController.setGateBlocked(blocked)
            if blocked {
                disconnectAllTransports()
            }
        }
        .vampSplashWindow(.macClient(version: Self.versionString))
        .vampDeclaredAgeRangeGate(
            model: ageGate,
            appName: "Vamp Control",
            isReady: true,
            onBlocked: {
                assistant.disconnect()
                screenSharing.disconnect()
                await environment.sessionCoordinator.endSession()
                await ActiveTransportRegistry.shared.disconnectAll(reason: "ageGate")
            },
            onGateStateChanged: { state in
                menuBarController.setGateBlocked(state.isBlockingInteraction)
                if state.isBlockingInteraction {
                    assistant.disconnect()
                    screenSharing.disconnect()
                    Task { await ActiveTransportRegistry.shared.disconnectAll(reason: "ageGate") }
                }
            }
        )
    }

    private func disconnectAllTransports() {
        assistant.disconnect()
        screenSharing.disconnect()
        Task {
            await environment.sessionCoordinator.endSession()
            await ActiveTransportRegistry.shared.disconnectAll(reason: "ageGate")
        }
    }
}

/// Secondary detachable window opened via `WindowGroup(for:)` across Spaces.
private struct MacDetachedSessionWindowView: View {
    let target: MacSessionWindowTarget?
    @ObservedObject var environment: ClientAppEnvironment
    @ObservedObject var usage: DailyStreamingUsage
    @ObservedObject var unlock: StreamingUnlockStore
    @ObservedObject var ageGate: DeclaredAgeRangeGateModel
    @StateObject private var detachedEnvironment = MacClientEnvironmentFactory.make()
    @StateObject private var assistant = MacAssistantSession()
    @StateObject private var screenSharing = MacScreenSharingSessionModel()

    var body: some View {
        Group {
            if ageGate.isGateActive {
                VStack(spacing: 12) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(ageGate.isPendingInitialCheck ? "Completing age check…" : "Window unavailable")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MacBrand.pageBackdrop)
            } else {
                MacShellView(
                    environment: detachedEnvironment,
                    assistant: assistant,
                    screenSharing: screenSharing,
                    usage: usage,
                    unlock: unlock,
                    initialTarget: target
                )
            }
        }
        .onChange(of: ageGate.isGateActive) { blocked in
            if blocked {
                assistant.disconnect()
                screenSharing.disconnect()
                Task { await detachedEnvironment.sessionCoordinator.endSession() }
            }
        }
    }
}

/// Extends the Vamp backdrop up through the title bar and keeps the window's
/// own surface opaque.
struct MacClientWindowConfigurator: NSViewRepresentable {
    let extendsUnderTitleBar: Bool
    let hidesNativeTitle: Bool
    var floatsOnTop: Bool = false

    final class Coordinator {
        var appliedExtends: Bool?
        var appliedHidesTitle: Bool?
        var appliedFloatsOnTop: Bool?
        weak var appliedWindow: NSWindow?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            applyIfNeeded(to: view.window, coordinator: coordinator, isFirstConfiguration: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            applyIfNeeded(to: nsView.window, coordinator: coordinator, isFirstConfiguration: false)
        }
    }

    private func applyIfNeeded(to window: NSWindow?, coordinator: Coordinator, isFirstConfiguration: Bool) {
        guard let window else { return }
        if coordinator.appliedWindow === window,
           coordinator.appliedExtends == extendsUnderTitleBar,
           coordinator.appliedHidesTitle == hidesNativeTitle,
           coordinator.appliedFloatsOnTop == floatsOnTop {
            return
        }
        coordinator.appliedWindow = window
        coordinator.appliedExtends = extendsUnderTitleBar
        coordinator.appliedHidesTitle = hidesNativeTitle
        coordinator.appliedFloatsOnTop = floatsOnTop
        configure(window, isFirstConfiguration: isFirstConfiguration)
    }

    private func configure(_ window: NSWindow?, isFirstConfiguration: Bool) {
        guard let window else { return }
        window.isOpaque = true
        window.backgroundColor = .windowBackgroundColor
        window.titlebarAppearsTransparent = extendsUnderTitleBar
        if extendsUnderTitleBar {
            window.styleMask.insert(.fullSizeContentView)
        } else {
            window.styleMask.remove(.fullSizeContentView)
        }
        window.toolbarStyle = .unifiedCompact
        window.toolbar?.showsBaselineSeparator = !extendsUnderTitleBar
        window.titleVisibility = hidesNativeTitle ? .hidden : .visible
        window.level = floatsOnTop ? .floating : .normal
        if floatsOnTop {
            window.collectionBehavior.insert(.canJoinAllSpaces)
        } else {
            window.collectionBehavior.remove(.canJoinAllSpaces)
        }

        guard isFirstConfiguration else { return }
        window.initialFirstResponder = nil
        if window.firstResponder is NSTextView {
            window.makeFirstResponder(nil)
        }
    }
}

/// Opens a new detachable Vamp Control window (⌘N) for multi-Mac / multi-display work across Spaces.
private struct MacNewWindowCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("New Window") {
            openWindow(value: MacSessionWindowTarget(kind: .hosts, instanceID: UUID()))
        }
        .keyboardShortcut("n", modifiers: .command)
    }
}

/// Menu command to rescan the local network for hosts (⌘R). Disabled while a
/// session is live, where the hosts list isn't on screen.
private struct MacRefreshCommand: View {
    @ObservedObject var environment: ClientAppEnvironment
    @ObservedObject private var coordinator: ClientSessionCoordinator
    @FocusedObject private var assistant: MacAssistantSession?

    init(environment: ClientAppEnvironment) {
        self.environment = environment
        self.coordinator = environment.sessionCoordinator
    }

    var body: some View {
        Button("Refresh Hosts") {
            Task { await environment.sharedHostsViewModel.refresh() }
        }
        .keyboardShortcut("r", modifiers: .command)
        .disabled((coordinator.phase != .idle && coordinator.phase != .error) || assistant?.connected != nil)
    }
}

/// Active session shortcuts (`⌃⌥S`, `⌃⌥T`, `⌃⌥A`, `⌃⌥⇥`).
private struct MacSessionActionCommands: View {
    @FocusedValue(\.sessionActions) private var actions

    var body: some View {
        Button("Save Screenshot…") {
            actions?.captureScreenshot?()
        }
        .keyboardShortcut("s", modifiers: [.control, .option])
        .disabled(actions?.canScreenshot != true)

        Button("Open Terminal…") {
            actions?.openTerminal?()
        }
        .keyboardShortcut("t", modifiers: [.control, .option])
        .disabled(actions?.canOpenTerminal != true)

        Button("Choose an App…") {
            actions?.chooseApp?()
        }
        .keyboardShortcut("a", modifiers: [.control, .option])
        .disabled(actions?.canChooseApp != true)

        Button("Send Switch Apps (⌘Tab)") {
            actions?.sendCommandTab?()
        }
        .keyboardShortcut(.tab, modifiers: [.control, .option])
        .disabled(actions?.canSendCommandTab != true)
    }
}

/// Menu command to end the active session (⇧⌘D).
private struct MacDisconnectCommand: View {
    @ObservedObject var environment: ClientAppEnvironment
    @ObservedObject private var coordinator: ClientSessionCoordinator
    @FocusedObject private var assistant: MacAssistantSession?
    @FocusedObject private var screenSharing: MacScreenSharingSessionModel?

    init(environment: ClientAppEnvironment) {
        self.environment = environment
        self.coordinator = environment.sessionCoordinator
    }

    var body: some View {
        Button("Disconnect from Host") {
            if let assistant, assistant.connected != nil {
                assistant.disconnect()
            } else if let screenSharing, screenSharing.isConnectedOrConnecting {
                screenSharing.disconnect()
            } else {
                Task { await coordinator.endSession() }
            }
        }
        .keyboardShortcut("d", modifiers: [.command, .shift])
        .disabled(coordinator.phase == .idle && assistant?.connected == nil && screenSharing?.isConnectedOrConnecting != true)
    }
}

/// Commands edit only the active connection; two windows never share sizing.
private struct MacDisplayModeCommands: View {
    @FocusedBinding(\.remoteDisplayMode) private var displayModeRaw: String?
    @FocusedBinding(\.remoteFloatsOnTop) private var floatsOnTop: Bool?
    @FocusedValue(\.keepsDisplayShortcutsLocal) private var keepsDisplayShortcutsLocal
    @FocusedValue(\.cycleRemoteDisplay) private var cycleRemoteDisplay

    var body: some View {
        Group {
            Button("Fit Display") { displayModeRaw = DisplayMappingEngine.DisplayMode.fitDisplay.rawValue }
                .keyboardShortcut(keepsDisplayShortcutsLocal == false ? nil : KeyboardShortcut("0", modifiers: .command))
            Button("Fill Window") { displayModeRaw = DisplayMappingEngine.DisplayMode.fillScreen.rawValue }
                .keyboardShortcut(keepsDisplayShortcutsLocal == false ? nil : KeyboardShortcut("1", modifiers: .command))
            Button("Actual Size") { displayModeRaw = DisplayMappingEngine.DisplayMode.actualSize.rawValue }
                .keyboardShortcut(keepsDisplayShortcutsLocal == false ? nil : KeyboardShortcut("2", modifiers: .command))
        }
        .disabled(displayModeRaw == nil)
        Divider()
        Group {
            Button("Previous Display") { cycleRemoteDisplay?(-1) }
                .keyboardShortcut("[", modifiers: [.control, .option])
            Button("Next Display") { cycleRemoteDisplay?(1) }
                .keyboardShortcut("]", modifiers: [.control, .option])
        }
        .disabled(cycleRemoteDisplay == nil)
        Divider()
        Button(floatsOnTop == true ? "Exit Float on Top" : "Float Window on Top") {
            floatsOnTop?.toggle()
        }
        .keyboardShortcut("p", modifiers: [.command, .control])
        .disabled(floatsOnTop == nil)
    }
}
