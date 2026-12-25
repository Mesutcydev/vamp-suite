import AppKit
import SwiftUI
import SharedModels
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
    }
}

@main
struct MacClientApp: App {
    @NSApplicationDelegateAdaptor(MacClientAppDelegate.self) private var appDelegate
    @StateObject private var environment = MacClientEnvironmentFactory.make()
    @StateObject private var menuBarController = MacMenuBarController()
    @StateObject private var usage = DailyStreamingUsage()
    @StateObject private var unlock = StreamingUnlockStore()
    @StateObject private var ageGate = DeclaredAgeRangeGateModel()
    @AppStorage(MacMenuBarPreference.storageKey)
    private var menuBarPreference = MacMenuBarPreference.disabledValue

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
            CommandMenu("Session") {
                MacRefreshCommand(environment: environment)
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
        Settings { MacSettingsScreen(environment: environment, usage: usage, unlock: unlock) }
    }

    private var clientWindow: some View {
        MacShellView(environment: environment, usage: usage, unlock: unlock)
                .frame(minWidth: 760, minHeight: 480)
                .task {
                    menuBarController.configure(environment: environment)
                    menuBarController.setEnabled(MacMenuBarPreference.isEnabled(menuBarPreference))
                }
                .onChange(of: menuBarPreference) { newValue in
                    menuBarController.setEnabled(MacMenuBarPreference.isEnabled(newValue))
                }
                .vampSplashWindow(.macClient(version: Self.versionString))
                .vampDeclaredAgeRangeGate(
                    model: ageGate,
                    appName: "Vamp Control",
                    isReady: true,
                    onBlocked: {
                        await environment.sessionCoordinator.disconnect()
                    }
                )
    }
}

/// Extends the Vamp backdrop up through the title bar and keeps the window's
/// own surface opaque.
///
/// Two separate things were wrong before. The window was forced fully
/// transparent, so the desktop wallpaper — not the app — decided the contrast
/// behind every label. And the title bar stayed opaque on top of that, leaving a
/// hard seam across the top of the window. The window is now opaque and painted
/// with the product's backdrop art, while the title bar is transparent so that
/// art runs behind the toolbar as one continuous glass surface.
struct MacClientWindowConfigurator: NSViewRepresentable {
    /// True on the host list, where the backdrop art should run behind the
    /// toolbar as one continuous glass surface. False during a session: a
    /// full-size content view would push the remote video under the title bar,
    /// putting the top of the remote screen behind the controls and floating
    /// those controls over whatever the remote Mac happens to be showing.
    let extendsUnderTitleBar: Bool
    /// The host list draws its own centred wordmark, so AppKit's title — which
    /// it wedges in beside the leading toolbar items — is hidden there. Sessions
    /// also hide it because the status control already names the remote Mac.
    let hidesNativeTitle: Bool
    /// When true, floats the live session window above other apps across Spaces
    /// (macOS Picture-in-Picture / always-on-top mini window).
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
        // AppKit makes the first text field in the window key on launch. The only
        // one here is "Add a Mac by IP", so the app opened with a blue focus ring
        // shouting for attention before the user had any intent to type.
        window.initialFirstResponder = nil
        if window.firstResponder is NSTextView {
            window.makeFirstResponder(nil)
        }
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
