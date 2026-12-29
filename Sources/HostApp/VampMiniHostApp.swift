#if VAMP_MINI_HOST && os(macOS)
import AppKit
import Combine
import Darwin
import SwiftUI
import SharedModels
import SharedUtilities
import SharedUI
import Diagnostics
import Permissions
import SharedProtocol
import UniformTypeIdentifiers

/// Both store and website editions use the existing Vamp Host bundle ID and
/// P-256 identity so upgrades preserve TCC grants and trusted pairings.
private enum VampMiniHostStorage {
    static let identityTag = "com.remotedesktop.host.p256"

    static var trustedPeerDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("RemoteDesktopTool", isDirectory: true)
        #if !VAMP_APP_STORE
        migrateMiniHostPeersIfNeeded(into: directory)
        #endif
        return directory
    }

    #if !VAMP_APP_STORE
    /// Decodes `trusted_peers.json` using the default Apple-epoch date strategy
    /// (`PersistentTrustedPeerStore`'s format), falling back to `.iso8601` for older files.
    private static func decodePeers(from data: Data) -> [TrustedPeer]? {
        let defaultDecoder = JSONDecoder()
        if let peers = try? defaultDecoder.decode([TrustedPeer].self, from: data) {
            return peers
        }
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        return try? isoDecoder.decode([TrustedPeer].self, from: data)
    }

    /// Merges any peers saved in the earlier `Vamp Mini Host/trusted_peers.json` folder into
    /// the shared `RemoteDesktopTool/trusted_peers.json` file (preserving all revocations) so
    /// upgrading from either Vamp Host or earlier Vamp Sync never loses pairings or un-revokes peers.
    private static func migrateMiniHostPeersIfNeeded(into sharedDirectory: URL) {
        let fm = FileManager.default
        let legacyMiniDir = sharedDirectory.appendingPathComponent("Vamp Mini Host", isDirectory: true)
        let legacyMiniFile = legacyMiniDir.appendingPathComponent("trusted_peers.json")
        guard fm.fileExists(atPath: legacyMiniFile.path) else { return }

        let targetFile = sharedDirectory.appendingPathComponent("trusted_peers.json")
        try? fm.createDirectory(at: sharedDirectory, withIntermediateDirectories: true)

        if !fm.fileExists(atPath: targetFile.path) {
            try? fm.copyItem(at: legacyMiniFile, to: targetFile)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetFile.path)
            return
        }

        // Always re-encode with default Apple-epoch JSONEncoder() to match PersistentTrustedPeerStore.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        guard let existingData = try? Data(contentsOf: targetFile),
              let miniData = try? Data(contentsOf: legacyMiniFile),
              var merged = decodePeers(from: existingData),
              let miniPeers = decodePeers(from: miniData) else {
            return
        }

        var changed = false
        for miniPeer in miniPeers {
            if let idx = merged.firstIndex(where: { $0.fingerprint == miniPeer.fingerprint || $0.id == miniPeer.id }) {
                if miniPeer.isRevoked && !merged[idx].isRevoked {
                    merged[idx].isRevoked = true
                    changed = true
                }
            } else {
                merged.append(miniPeer)
                changed = true
            }
        }
        if changed, let encoded = try? encoder.encode(merged) {
            try? encoded.write(to: targetFile, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetFile.path)
        }
    }
    #endif
}

@main
struct VampMiniHostApp: App {
    private static let environment = HostAppEnvironment.placeholder(
        mode: .mini,
        identityTag: VampMiniHostStorage.identityTag,
        trustedPeerDirectory: VampMiniHostStorage.trustedPeerDirectory
    )

    @NSApplicationDelegateAdaptor(VampMiniHostAppDelegate.self) private var appDelegate

    init() {
        _ = Self.environment
    }

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
private final class VampMiniHostAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSMenuItemValidation {
    private var environment: HostAppEnvironment?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var phaseObserver: AnyCancellable?
    private var trustPromptObserver: AnyCancellable?
    private var filePromptObserver: AnyCancellable?
    private var permissionObserver: AnyCancellable?
    private var ageGateObserver: AnyCancellable?
    private var ageGateCheckObserver: AnyCancellable?
    private let ageGate = DeclaredAgeRangeGateModel()
    private let updater = VampSyncUpdater()
    private weak var statusDotView: VampSyncMenuBarStatusDotView?

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if !VAMP_APP_STORE
        HostWatchdogInstaller.removeLegacyAgent()
        #endif
        NSApp.setActivationPolicy(.accessory)
        updater.start()
        startRuntimeWhenReady(attempt: 0)
    }

    func applicationWillTerminate(_ notification: Notification) {
        HostAppEnvironment.shared?.prepareForTerminationSync()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            handleDeepLink(url)
        }
    }

    private func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "vampminihost" else { return }
        let action: String
        if url.host?.lowercased() == "action" {
            action = url.lastPathComponent.lowercased()
        } else {
            action = url.host?.lowercased() ?? ""
        }
        guard environment != nil else { return }
        switch action {
        case "start":
            startRuntimeWithAgeGate()
        case "stop":
            stopRuntimeWithConfirmation()
        case "restart":
            restartRuntimeWithConfirmation()
        case "open", "":
            openPopover()
        default:
            break
        }
    }

    private func startRuntimeWhenReady(attempt: Int) {
        if let environment = HostAppEnvironment.shared {
            installStatusItemIfNeeded(environment: environment)
            #if VAMP_APP_STORE
            Task { @MainActor in
                let requiresCheck = await DeclaredAgeRangeAvailability.requiresRegulatoryCheck()
                if requiresCheck {
                    showTrustPromptPopover()
                    if ageGate.hasCompletedInitialCheck && !ageGate.isBlocked {
                        await environment.startRuntimeIfNeeded()
                    }
                } else {
                    ageGate.setRequiresBlockingCheck(false)
                    await environment.startRuntimeIfNeeded()
                }
            }
            #else
            Task { @MainActor in
                await environment.startRuntimeIfNeeded()
            }
            #endif
            return
        }

        guard attempt < 50 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.startRuntimeWhenReady(attempt: attempt + 1)
        }
    }

    private func installStatusItemIfNeeded(environment: HostAppEnvironment) {
        guard statusItem == nil else { return }
        self.environment = environment

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = statusImage(for: environment.sessionCoordinator.phase)
            button.image?.isTemplate = true
            button.toolTip = "\(VampProductIdentity.syncName)"
            button.target = self
            button.action = #selector(statusItemPressed(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])

            let dotView = VampSyncMenuBarStatusDotView()
            dotView.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(dotView)
            NSLayoutConstraint.activate([
                dotView.widthAnchor.constraint(equalToConstant: 9),
                dotView.heightAnchor.constraint(equalToConstant: 9),
                dotView.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -2),
                dotView.topAnchor.constraint(equalTo: button.topAnchor, constant: 2)
            ])
            statusDotView = dotView
        }
        statusItem = item

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: VampSyncCompanionDesign.width, height: VampSyncCompanionDesign.height)
        let controller = NSHostingController(
            rootView: VampSyncCompanionPopover(
                environment: environment,
                updater: updater,
                ageGate: ageGate,
                screenVisibleHeightProvider: { [weak self] in
                    self?.statusItem?.button?.window?.screen?.visibleFrame.height
                        ?? NSScreen.main?.visibleFrame.height
                        ?? 800
                },
                onClose: { [weak self] in self?.closePopover() }
            )
        )
        // Let the popover follow the SwiftUI content's own height instead of
        // staying at the fixed size above.
        controller.sizingOptions = [.preferredContentSize]
        popover.contentViewController = controller
        self.popover = popover

        phaseObserver = environment.sessionCoordinator.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusItem()
            }

        // Mini Host is menu-bar-only, so it has no dashboard window for the
        // shared trust gate to bring forward. Present the popover as soon as
        // a new client reaches the approval gate; otherwise pairing silently
        // expires while the approval card is hidden.
        trustPromptObserver = environment.$pendingTrustPrompt
            .receive(on: RunLoop.main)
            .sink { [weak self] prompt in
                let hasPendingPrompt = (prompt != nil) || (self?.environment?.fileTransferStore.pendingPrompt != nil)
                self?.popover?.behavior = hasPendingPrompt ? .semitransient : .transient
                self?.updateStatusItem()
                guard prompt != nil else { return }
                DispatchQueue.main.async { [weak self] in
                    self?.showTrustPromptPopover()
                }
            }

        filePromptObserver = environment.fileTransferStore.$pendingPrompt
            .receive(on: RunLoop.main)
            .sink { [weak self] prompt in
                let hasPendingPrompt = (prompt != nil) || (self?.environment?.pendingTrustPrompt != nil)
                self?.popover?.behavior = hasPendingPrompt ? .semitransient : .transient
                self?.updateStatusItem()
                guard prompt != nil else { return }
                DispatchQueue.main.async { [weak self] in
                    self?.showTrustPromptPopover()
                }
            }

        permissionObserver = environment.permissionsViewModel.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                self?.updateStatusItem()
            }

        #if VAMP_APP_STORE
        ageGateObserver = ageGate.$evaluation
            .receive(on: RunLoop.main)
            .sink { [weak self] evaluation in
                guard let self, evaluation.isBlocked else { return }
                Task { @MainActor in
                    await self.environment?.stopRuntime()
                }
            }
        ageGateCheckObserver = ageGate.$hasCompletedInitialCheck
            .dropFirst()
            .filter { $0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.ageGate.isBlocked, let environment = self.environment else { return }
                Task { @MainActor in
                    await environment.startRuntimeIfNeeded()
                }
            }
        #endif
        updateStatusItem()
    }

    private func statusImage(for phase: HostSessionCoordinator.SessionPhase) -> NSImage? {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            NSColor.black.setFill()
            let path = VampSyncBrandMark().path(in: rect.insetBy(dx: 1.5, dy: 2.5))
            context.addPath(path.cgPath)
            context.fillPath(using: .evenOdd)
            return true
        }
        image.accessibilityDescription = phase == .error ? String(localized: "\(VampProductIdentity.syncName) needs attention") : "\(VampProductIdentity.syncName)"
        image.isTemplate = true
        return image
    }

    private func updateStatusItem() {
        guard let environment else { return }
        statusItem?.button?.image = statusImage(for: environment.sessionCoordinator.phase)
        statusItem?.button?.image?.isTemplate = true

        let dotState: VampSyncMenuBarStatusDotView.State
        // A missing Screen Recording or Accessibility grant makes every stream fail, so it is a
        // problem worth flagging in the menu bar, not only inside the closed panel.
        if environment.sessionCoordinator.phase == .error || !environment.permissionsViewModel.blockers.isEmpty {
            dotState = .problem
        } else if environment.pendingTrustPrompt != nil || environment.fileTransferStore.pendingPrompt != nil {
            dotState = .approval
        } else if environment.sessionCoordinator.phase == .streaming {
            dotState = .streaming
        } else {
            dotState = .none
        }
        statusDotView?.state = dotState
        // The dot is color only; say the same thing in words.
        let status = "\(VampProductIdentity.syncName): \(statusMenuTitle)"
        statusItem?.button?.toolTip = status
        statusItem?.button?.setAccessibilityLabel(status)
    }

    @objc private func statusItemPressed(_ sender: NSStatusBarButton) {
        // Accessibility activation can send the action without a mouse event.
        // Only a real secondary click opens the context menu; every other
        // activation opens the same popover as a primary click.
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            NSMenu.popUpContextMenu(makeContextMenu(), with: event, for: sender)
        } else {
            togglePopover(relativeTo: sender)
        }
    }

    private func togglePopover(relativeTo button: NSStatusBarButton) {
        guard let popover else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            makePopoverWindowTransparent()
            if #available(macOS 14.0, *) {
                NSApp.activate()
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    /// Liquid Glass needs real desktop pixels behind the SwiftUI hierarchy.
    /// NSPopover otherwise supplies an opaque system background that turns every
    /// material surface into a flat gray card.
    private func makePopoverWindowTransparent() {
        guard let view = popover?.contentViewController?.view else { return }
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        guard let window = view.window else { return }
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true

        // Clear only the popover frame/content layers once instead of recursively
        // walking and forcing layers on every SwiftUI descendant.
        if let contentView = window.contentView {
            contentView.wantsLayer = true
            contentView.layer?.backgroundColor = NSColor.clear.cgColor
            if let superview = contentView.superview {
                superview.wantsLayer = true
                superview.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu(title: "\(VampProductIdentity.syncName)")
        addMenuItem("Open \(VampProductIdentity.syncName)", symbol: "menubar.arrow.up.rectangle", subtitle: statusMenuTitle,
                    action: #selector(openPopover), to: menu)

        addSection("This Mac", to: menu)
        addMenuItem(isRuntimeActive ? "Stop Host" : "Start Host", symbol: isRuntimeActive ? "stop.fill" : "play.fill",
                    action: #selector(toggleRuntime), to: menu)
        addMenuItem("Restart Host", symbol: "arrow.clockwise", action: #selector(restartRuntime), to: menu)

        addSection("Pairing", to: menu)
        addMenuItem("Copy Address", symbol: "network",
                    subtitle: localIPv4AddressForPairing().map { vampSyncMenuLeftToRight("\($0):\(RemoteDesktopConstants.defaultSignalingPort)") },
                    action: #selector(copyPairingAddress), to: menu)
        addMenuItem("Copy Fingerprint", symbol: "checkmark.shield",
                    subtitle: (environment?.hostIdentity.publicKeyFingerprint).map { vampSyncMenuLeftToRight(vampSyncMenuChunks($0).prefix(3).joined(separator: " ") + " …") },
                    action: #selector(copyHostFingerprint), to: menu)

        addSection("Access", to: menu)
        let missing = Set(environment?.permissionsViewModel.blockers.map(\.kind) ?? [])
        addMenuItem("Screen Recording…", symbol: "record.circle", badge: missing.contains(.screenRecording) ? "Needed" : nil,
                    action: #selector(openScreenRecordingSettings), to: menu)
        if environment?.runtimePolicy.canRequestAccessibilityPermission == true {
            addMenuItem("Accessibility…", symbol: "accessibility", badge: missing.contains(.accessibility) ? "Needed" : nil,
                        action: #selector(openAccessibilitySettings), to: menu)
        }
        // Terminal Mode is carried over from an older Vamp Host install, so it can be on without
        // anything in this app saying so. Show it, and let it be switched.
        if environment?.runtimePolicy.supportsTerminalSessions == true {
            addMenuItem("Terminal Mode", symbol: "terminal", subtitle: String(localized: "Safari terminal and Chat"),
                        action: #selector(toggleTerminalMode), to: menu)
                .state = environment?.terminalModeEnabled == true ? .on : .off
        }
        // Apps that predate the signed key exchange send their session token unsealed. Accepted by
        // default so no installed app stops working; switch off once every device is updated.
        addMenuItem("Allow Older Vamp Apps", symbol: "clock.arrow.circlepath", subtitle: String(localized: "Accepts an unsealed token"),
                    action: #selector(toggleLegacyClients), to: menu)
            .state = HostSessionTokenPolicy.acceptsLegacyPlaintextToken ? .on : .off
        menu.addItem(.separator())

        #if VAMP_APP_STORE
        addMenuItem("Get the Full-Control Website Edition…", symbol: "arrow.up.right.square", action: #selector(openWebsiteEdition), to: menu)
        #endif
        addMenuItem(VampSyncUpdater.usesStoreUpdates ? "App Store Updates…" : "Check for Updates…", symbol: "arrow.down.circle",
                    action: #selector(checkForUpdatesFromMenu), to: menu)
        addMenuItem("Quit \(VampProductIdentity.syncName)", symbol: "power", action: #selector(quitApp), keyEquivalent: "q", to: menu)
        return menu
    }

    private func addSection(_ title: LocalizedStringResource, to menu: NSMenu) {
        menu.addItem(.separator())
        if #available(macOS 14.0, *) { menu.addItem(.sectionHeader(title: String(localized: title))) }
    }

    /// Subtitles need macOS 14.4 and badges macOS 14; older systems show the title alone.
    @discardableResult
    private func addMenuItem(
        _ title: LocalizedStringResource,
        symbol: String,
        subtitle: String? = nil,
        badge: LocalizedStringResource? = nil,
        action: Selector,
        keyEquivalent: String = "",
        to menu: NSMenu
    ) -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: title), action: action, keyEquivalent: keyEquivalent)
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        #if compiler(>=6.4) // macOS 27 SDK: menu icons are hidden unless asked for.
        if #available(macOS 27.0, *) { item.preferredImageVisibility = .visible }
        #endif
        if #available(macOS 14.4, *) { item.subtitle = subtitle }
        if #available(macOS 14.0, *), let badge { item.badge = NSMenuItemBadge(string: String(localized: badge)) }
        menu.addItem(item)
        return item
    }

    private var isRuntimeActive: Bool {
        guard let phase = environment?.sessionCoordinator.phase else { return false }
        return phase != .idle && phase != .error
    }

    private var statusMenuTitle: String {
        guard let environment else { return String(localized: "Starting") }
        if environment.pendingTrustPrompt != nil { return String(localized: "Pairing approval required") }
        if environment.fileTransferStore.pendingPrompt != nil { return String(localized: "File transfer approval required") }
        if let blocker = environment.permissionsViewModel.blockers.first { return String(localized: "\(blocker.localizedTitle) required") }
        switch environment.sessionCoordinator.phase {
        case .streaming: return String(localized: "Connected")
        case .advertising, .awaitingClient: return String(localized: "Ready")
        case .error: return String(localized: "Needs attention")
        case .idle: return String(localized: "Stopped")
        default: return String(localized: "Starting")
        }
    }

    @objc private func openPopover() {
        guard let button = statusItem?.button else { return }
        if popover?.isShown != true { togglePopover(relativeTo: button) }
    }

    private func showTrustPromptPopover() {
        guard let button = statusItem?.button else { return }
        if popover?.isShown != true {
            togglePopover(relativeTo: button)
        }
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private var isStartBlockedByAgeGate: Bool {
        ageGate.isPendingInitialCheck || ageGate.isBlocked
    }

    private func startRuntimeWithAgeGate() {
        guard let environment else { return }
        guard !isStartBlockedByAgeGate else {
            openPopover()
            return
        }
        Task { await environment.startRuntimeIfNeeded() }
    }

    private func stopRuntimeWithConfirmation() {
        guard let environment else { return }
        confirmEndingClientSession(restarting: false) {
            Task { await environment.stopRuntime() }
        }
    }

    private func restartRuntimeWithConfirmation() {
        guard let environment else { return }
        guard !isStartBlockedByAgeGate else {
            openPopover()
            return
        }
        confirmEndingClientSession(restarting: true) {
            Task {
                await environment.stopRuntime()
                await environment.startRuntimeIfNeeded()
            }
        }
    }

    @objc private func toggleRuntime() {
        // Capture intent before any modal confirmation alert so state drift
        // while the alert is open cannot invert stop vs. start.
        let shouldStop = isRuntimeActive
        if shouldStop {
            stopRuntimeWithConfirmation()
        } else {
            startRuntimeWithAgeGate()
        }
    }

    @objc private func restartRuntime() {
        restartRuntimeWithConfirmation()
    }

    /// Stopping or restarting while a device is connected ends its session, so ask first.
    private func confirmEndingClientSession(restarting: Bool, onConfirm: @escaping () -> Void) {
        guard let environment, environment.sessionCoordinator.connectedClientName != nil else {
            onConfirm()
            return
        }
        let hasTerminals = environment.runtimePolicy.supportsTerminalSessions && environment.terminalModeEnabled
        DispatchQueue.main.async {
            activateVampSyncForModalAlert()
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = restarting ? String(localized: "Restart Vamp Sync?") : String(localized: "Stop Vamp Sync?")
            alert.informativeText = hasTerminals
                ? String(localized: "The connected device will be disconnected, and any running terminal sessions or agents will exit.")
                : String(localized: "The connected device will be disconnected.")
            alert.addButton(withTitle: restarting ? String(localized: "Restart Host") : String(localized: "Stop Host"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.runModal() == .alertFirstButtonReturn {
                onConfirm()
            }
        }
    }

    @objc private func toggleLegacyClients() {
        UserDefaults.standard.set(
            !HostSessionTokenPolicy.acceptsLegacyPlaintextToken,
            forKey: HostSessionTokenPolicy.legacyClientsDefaultsKey
        )
    }

    @objc private func toggleTerminalMode() {
        guard let environment else { return }
        if environment.terminalModeEnabled {
            environment.setTerminalModeEnabled(false)
            return
        }
        DispatchQueue.main.async {
            activateVampSyncForModalAlert()
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Turn on Terminal Mode?")
            alert.informativeText = String(localized: "Paired devices, and the Safari terminal on this Mac's Tailscale address, will be able to open shells and run coding agents as you. Only turn it on if you use them.")
            alert.addButton(withTitle: String(localized: "Turn On"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            environment.setTerminalModeEnabled(true)
        }
    }

    @objc private func copyPairingAddress() {
        guard let address = localIPv4AddressForPairing() else { return }
        copyToPasteboard("\(address):\(RemoteDesktopConstants.defaultSignalingPort)")
    }

    @objc private func copyHostFingerprint() {
        guard let fingerprint = environment?.hostIdentity.publicKeyFingerprint else { return }
        copyToPasteboard(fingerprint)
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @objc private func openScreenRecordingSettings() {
        guard let environment else { return }
        Task { await environment.permissionsViewModel.openSettings(for: .screenRecording) }
    }

    @objc private func openAccessibilitySettings() {
        guard let environment else { return }
        Task { await environment.permissionsViewModel.openSettings(for: .accessibility) }
    }

    @objc private func openWebsiteEdition() {
        NSWorkspace.shared.open(VampProductLinks.syncEditions)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    @objc private func checkForUpdatesFromMenu() {
        closePopover()
        updater.checkForUpdates()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdatesFromMenu) {
            return updater.canCheckForUpdates
        }
        // Grey the item out instead of copying nothing: it needs a running host and a
        // LAN address to hand out.
        if menuItem.action == #selector(copyPairingAddress) {
            return isRuntimeActive && !isStartBlockedByAgeGate && localIPv4AddressForPairing() != nil
        }
        if menuItem.action == #selector(toggleRuntime), !isRuntimeActive {
            return !isStartBlockedByAgeGate
        }
        if menuItem.action == #selector(restartRuntime) {
            return !isStartBlockedByAgeGate
        }
        return true
    }

    private func closePopover() {
        popover?.performClose(nil)
    }
}

private extension FriendlyPermissionStatus {
    /// The permission service names these in English; the panel uses the app's translation.
    var localizedTitle: String {
        switch kind {
        case .screenRecording: String(localized: "Screen Recording")
        case .accessibility: String(localized: "Accessibility")
        default: title
        }
    }
}

private enum VampSyncAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var systemImage: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private final class VampSyncMenuBarStatusDotView: NSView {
    enum State: Equatable {
        case none
        case streaming
        case approval
        case problem
    }

    var state: State = .none {
        didSet {
            isHidden = state == .none
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard state != .none, let context = NSGraphicsContext.current?.cgContext else { return }
        let dotColor: NSColor
        switch state {
        case .none: return
        case .streaming: dotColor = NSColor(calibratedRed: 0.298, green: 0.851, blue: 0.392, alpha: 1)
        case .approval: dotColor = NSColor(calibratedRed: 1.0, green: 0.8, blue: 0.0, alpha: 1)
        case .problem: dotColor = NSColor(calibratedRed: 1.0, green: 0.271, blue: 0.227, alpha: 1)
        }

        let ringRect = bounds.insetBy(dx: 0.4, dy: 0.4)
        NSColor.controlBackgroundColor.withAlphaComponent(0.95).setFill()
        context.fillEllipse(in: ringRect)
        dotColor.setFill()
        context.fillEllipse(in: bounds.insetBy(dx: 2.0, dy: 2.0))
    }
}

// MARK: - Vamp Sync menu panel

/// A 320 pt menu-style panel matching thevamp.app (design direction C,
/// "Menu bar object"): one flat warm sheet, hairline-separated rows, no cards,
/// no crimson. Tokens and building blocks live in
/// `Sources/HostApp/VampSyncMenuStyle.swift`; this is the wiring.
/// Everything the old card panel could do stays reachable:
/// - Status row (when not Ready): Stop / Start / Fix / Retry.
/// - Network row: native menu, Local Wi-Fi or Tailscale.
/// - Paired devices row: pushes the in-panel devices page (revoke, pair again).
/// - Pair section: QR, fingerprint, copy actions via context menu.
/// - Settings… row: the old footer menu content, plus Start/Stop host and Access….
private enum VampSyncCompanionDesign {
    /// Starting size only. The popover then tracks its content — see
    /// `scrollHeight`. It used to be a hard 680pt whatever was on screen, which
    /// left a third of the panel empty whenever the host was idle.
    static let width: CGFloat = VampSyncMenuMetrics.width
    static let height: CGFloat = 300
    /// Below this the panel looks broken rather than compact.
    static let minScrollHeight: CGFloat = 150
    /// Above this the scroller takes over, so the popover never outgrows a
    /// laptop screen when a long device list is showing.
    static let maxScrollHeight: CGFloat = 560
}

/// Height of the popover's content, so the panel can size to it.
private struct VampSyncCompanionContentHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private enum VampSyncCompanionState: Equatable {
    case stopped
    case starting
    case ready
    case connected(client: String)
    case streaming(application: String, client: String)
    case permissionMissing(String)
    case error(String)
}

private enum VampSyncPanelPage: Equatable {
    case home
    case devices
    case access
    case diagnostics
}

private struct VampSyncCompanionPopover: View {
    @ObservedObject var environment: HostAppEnvironment
    let updater: VampSyncUpdater
    @ObservedObject var ageGate: DeclaredAgeRangeGateModel
    @ObservedObject private var permissionsViewModel: HostPermissionsViewModel
    @ObservedObject private var sessionCoordinator: HostSessionCoordinator
    @ObservedObject private var fileTransferStore: HostFileTransferStore
    @ObservedObject private var fileTransferSettings: HostFileTransferSettingsStore
    @ObservedObject private var outgoingFileTransfer: HostOutgoingFileTransferController
    let screenVisibleHeightProvider: () -> CGFloat
    let onClose: () -> Void

    @State private var page: VampSyncPanelPage = .home
    @State private var trustedPeers: [TrustedPeer] = []
    @State private var revokedPeers: [TrustedPeer] = []
    @State private var isRefreshing = false
    @State private var tailscaleInfo: TailscaleConnectionInfo?
    @State private var pairingNetwork = HostPairingAddress.Network.localWiFi
    @State private var hasRefreshedPairingNetwork = false
    @State private var copiedValue: String?
    @State private var deviceManagementError: String?
    @State private var diagnosticsExportStatus: String?
    @State private var recentSteps: [EventLogItem] = []
    @State private var framesPerSecond: Int?
    @State private var contentHeight: CGFloat = 0
    @State private var networkHovering = false
    @State private var dismissedIncomingHistoryID: UUID?
    @State private var expiredIncomingHistoryID: UUID?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("vampSyncAppearance") private var appearance = VampSyncAppearance.system
    @AppStorage("host.remoteUnlock.enabled") private var remoteUnlockEnabled = false
    @AppStorage("host.virtualDisplay.profilePreset") private var virtualDisplayPresetRaw = VirtualDisplayProfilePreset.widescreen16x9.rawValue
    @AppStorage(HostSessionTokenPolicy.legacyClientsDefaultsKey) private var allowLegacyClients = true
    @AppStorage(StreamFrameRate.fastDefaultsKey) private var streamsAt120 = false

    /// The panel is as tall as what it is showing, clamped to the status button's display.
    private var scrollHeight: CGFloat {
        let screenCap = max(
            VampSyncCompanionDesign.minScrollHeight,
            screenVisibleHeightProvider() - 200
        )
        let maxHeight = min(VampSyncCompanionDesign.maxScrollHeight, screenCap)
        return min(
            max(contentHeight, VampSyncCompanionDesign.minScrollHeight),
            maxHeight
        )
    }

    init(
        environment: HostAppEnvironment,
        updater: VampSyncUpdater,
        ageGate: DeclaredAgeRangeGateModel,
        screenVisibleHeightProvider: @escaping () -> CGFloat = { NSScreen.main?.visibleFrame.height ?? 800 },
        onClose: @escaping () -> Void
    ) {
        self.environment = environment
        self.updater = updater
        self.ageGate = ageGate
        self.screenVisibleHeightProvider = screenVisibleHeightProvider
        self.onClose = onClose
        _permissionsViewModel = ObservedObject(wrappedValue: environment.permissionsViewModel)
        _sessionCoordinator = ObservedObject(wrappedValue: environment.sessionCoordinator)
        _fileTransferStore = ObservedObject(wrappedValue: environment.fileTransferStore)
        _fileTransferSettings = ObservedObject(wrappedValue: environment.fileTransferSettings)
        _outgoingFileTransfer = ObservedObject(wrappedValue: environment.outgoingFileTransferController)
    }

    var body: some View {
        VampSyncMenuPanel {
            ScrollView {
                // ZStack, not Group: while one page fades into the next, the panel is as tall as
                // the taller of the two instead of their sum.
                ZStack(alignment: .top) {
                    switch page {
                    case .home: VStack(alignment: .leading, spacing: 0) { homePage }.transition(.opacity)
                    case .devices: devicesPage.transition(.opacity)
                    case .access: accessPage.transition(.opacity)
                    case .diagnostics: diagnosticsPage.transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: page)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: VampSyncCompanionContentHeight.self,
                            value: proxy.size.height
                        )
                    }
                }
            }
            .frame(height: scrollHeight)
            .onPreferenceChange(VampSyncCompanionContentHeight.self) { height in
                contentHeight = height
            }
        }
        .preferredColorScheme(appearance.colorScheme)
        .vampDeclaredAgeRangeGate(
            model: ageGate,
            appName: VampProductIdentity.syncName,
            isReady: true,
            onBlocked: {
                await environment.stopRuntime()
            }
        )
        .task { await refresh() }
        .task { await sampleStreamingRate() }
        .task(id: fileTransferStore.history.first?.id) {
            guard let recent = fileTransferStore.history.first,
                  recent.status == .completed else { return }
            let remaining = 120 - Date().timeIntervalSince(recent.updatedAt)
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            expiredIncomingHistoryID = recent.id
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await permissionsViewModel.refresh(requestOSPromptIfNeeded: false) }
        }
        .vampSyncOnChange(of: environment.pendingTrustPrompt?.id) { promptID in
            if promptID != nil { page = .home }
            Task { await refreshPeers() }
        }
        .vampSyncOnChange(of: fileTransferStore.pendingPrompt?.id) { promptID in
            if promptID != nil { page = .home }
        }
        // An approved device is saved after its prompt closes, once the session starts.
        .vampSyncOnChange(of: sessionCoordinator.phase) { _ in
            Task { await refreshPeers() }
        }
        .alert("Device update failed", isPresented: Binding(
            get: { deviceManagementError != nil },
            set: { if !$0 { deviceManagementError = nil } }
        )) {
            Button("OK", role: .cancel) { deviceManagementError = nil }
        } message: {
            Text(deviceManagementError ?? String(localized: "Please try again."))
        }
    }

    // MARK: Home page

    @ViewBuilder private var homePage: some View {
        if let prompt = environment.pendingTrustPrompt {
            // The approval block sits above the header hairline and replaces the
            // Pair section until it is resolved. The popover stays open while it
            // is pending (`.semitransient`, set by the delegate).
            VampSyncMenuHeader(title: VampProductIdentity.syncName, statusLabel: "Approval needed", tone: .attention) {
                headerLogo
            }
            VampSyncMenuDivider()
            VampSyncMenuApproval(
                deviceName: prompt.displayName,
                fingerprint: prompt.fingerprint,
                wasRevoked: prompt.wasRevoked,
                onReject: {
                    guard environment.pendingTrustPrompt?.id == prompt.id else { return }
                    environment.resolveTrustPrompt(approved: false)
                },
                onApprove: {
                    guard environment.pendingTrustPrompt?.id == prompt.id else { return }
                    _ = environment.resolveTrustPrompt(approved: true, matchingFingerprint: prompt.fingerprint)
                }
            )
            VampSyncMenuDivider()
            infoRows
        } else if let filePrompt = fileTransferStore.pendingPrompt {
            VampSyncMenuHeader(title: VampProductIdentity.syncName, statusLabel: "Incoming file", tone: .attention) {
                headerLogo
            }
            VampSyncMenuDivider()
            incomingFileApprovalSection(filePrompt)
            VampSyncMenuDivider()
            infoRows
        } else {
            VampSyncMenuHeader(title: VampProductIdentity.syncName, statusLabel: statusLabel, tone: statusTone) {
                headerLogo
            }
            VampSyncMenuDivider()
            if state != .ready { statusRow }
            if let device = sessionCoordinator.refusedOlderAppDevice { olderAppRow(device: device) }
            fileTransferStatusSection
            infoRows
            VampSyncMenuDivider()
            if isRuntimeActive { pairSection }
            #if VAMP_APP_STORE
            VampSyncMenuRow(label: "Compare editions", value: String(localized: "View Only")) {
                NSWorkspace.shared.open(VampProductLinks.syncEditions)
            }
            #endif
        }
        VampSyncMenuDivider()
        VampSyncMenuSettingsRow(key: versionKey) { settingsMenu }
    }

    /// The Vamp brand mark (thevamp.app's logo), beside the app name.
    private var headerLogo: some View {
        VampSyncBrandMark()
            .fill(VampSyncMenuPalette(colorScheme: colorScheme).primary, style: FillStyle(eoFill: true))
            .frame(width: 19, height: 16)
            .accessibilityHidden(true)
    }

    /// Network and Paired devices. Both stay available while an approval is
    /// pending, so the pairing prompt never hides them.
    @ViewBuilder private var infoRows: some View {
        networkRow
        VampSyncMenuRow(label: "Paired devices", value: pairedDevicesValue, accessory: .push) {
            page = .devices
        }
        VampSyncMenuRow(label: "Connection diagnostics", value: diagnosticsSummaryValue, accessory: .push) {
            page = .diagnostics
        }
        if isClientAttached && !environment.runtimePolicy.isSandboxedDistribution && fileTransferSettings.isEnabled {
            VampSyncMenuRow(label: "Send file…", value: String(localized: "to device")) {
                Task { @MainActor in
                    await environment.sendFileToConnectedClient()
                }
            }
        }
    }

    private var diagnosticsSummaryValue: String {
        let codec = environment.encoderPipeline.encoderDiagnostics.configuredCodec?.rawValue.uppercased()
        if let fps = framesPerSecond, fps > 0, let codec {
            return "\(codec) · \(fps) fps"
        }
        if tailscaleInfo != nil {
            return "Tailscale"
        }
        return "LAN"
    }

    private func incomingFileApprovalSection(_ prompt: HostIncomingTransferPrompt) -> some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        let sizeText = ByteCountFormatter.string(fromByteCount: prompt.fileSize, countStyle: .file)
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(prompt.fileName)
                    .font(VampSyncMenuFont.text(14).weight(.medium))
                    .foregroundStyle(palette.primary)
                    .lineLimit(2)
                Text("\(sizeText) · Save to \(prompt.destinationDescription)")
                    .font(VampSyncMenuFont.text(12))
                    .foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Accept") {
                    environment.resolveFileTransferPrompt(approved: true)
                }
                .buttonStyle(VampSyncMenuButtonStyle(fill: palette.actionFill, ink: palette.actionInk))
                Button("Decline") {
                    environment.resolveFileTransferPrompt(approved: false)
                }
                .buttonStyle(VampSyncMenuButtonStyle(fill: palette.rowHover, ink: palette.primary))
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, VampSyncMenuMetrics.rowPaddingV + 2)
        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
    }

    @ViewBuilder private var fileTransferStatusSection: some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        if let outgoing = outgoingFileTransfer.activeTransfer {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Sending \(outgoing.fileName)")
                        .font(VampSyncMenuFont.text(13).weight(.medium))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                    switch outgoing.status {
                    case .preparing:
                        Text("Preparing file…")
                            .font(VampSyncMenuFont.text(12))
                            .foregroundStyle(palette.secondary)
                    case .waitingForClient:
                        Text("Waiting for device to accept…")
                            .font(VampSyncMenuFont.text(12))
                            .foregroundStyle(palette.secondary)
                    case .sending:
                        let pct = Int((outgoing.progress * 100).rounded())
                        Text("\(pct)% · \(ByteCountFormatter.string(fromByteCount: outgoing.transferredBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: outgoing.totalBytes, countStyle: .file))")
                            .font(VampSyncMenuFont.text(12))
                            .foregroundStyle(palette.secondary)
                    case .completed(let detail):
                        Text(detail.isEmpty ? String(localized: "Sent") : detail)
                            .font(VampSyncMenuFont.text(12))
                            .foregroundStyle(palette.secondary)
                    case .canceled:
                        Text("Canceled")
                            .font(VampSyncMenuFont.text(12))
                            .foregroundStyle(palette.secondary)
                    case .failed(let reason):
                        Text(reason)
                            .font(VampSyncMenuFont.text(12))
                            .foregroundStyle(palette.attentionInk)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                switch outgoing.status {
                case .preparing, .waitingForClient, .sending:
                    Button("Cancel") {
                        if let sessionID = sessionCoordinator.activeSessionID {
                            outgoingFileTransfer.cancelActiveTransfer(sessionID: sessionID)
                        }
                    }
                        .buttonStyle(VampSyncMenuButtonStyle(fill: palette.rowHover, ink: palette.primary))
                case .completed, .canceled, .failed:
                    Button("Done") { outgoingFileTransfer.dismissTransfer() }
                        .buttonStyle(VampSyncMenuButtonStyle(fill: palette.rowHover, ink: palette.primary))
                }
            }
            .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
            .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
            VampSyncMenuDivider()
        } else if let incoming = fileTransferStore.activeTransferSummary {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(incoming.fileName)
                        .font(VampSyncMenuFont.text(13).weight(.medium))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                    let pct = incoming.totalBytes > 0
                        ? Int((Double(incoming.transferredBytes) / Double(incoming.totalBytes) * 100).rounded())
                        : 0
                    Text(incoming.detail ?? String(localized: "Receiving · \(pct)%"))
                        .font(VampSyncMenuFont.text(12))
                        .foregroundStyle(palette.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
            .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
            VampSyncMenuDivider()
        } else if let recent = fileTransferStore.history.first,
                  recent.status == .completed,
                  recent.savedFileURL != nil,
                  recent.id != dismissedIncomingHistoryID,
                  recent.id != expiredIncomingHistoryID,
                  Date().timeIntervalSince(recent.updatedAt) < 120 {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(recent.fileName)
                        .font(VampSyncMenuFont.text(13).weight(.medium))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                    Text("Saved to \(recent.destinationDescription)")
                        .font(VampSyncMenuFont.text(12))
                        .foregroundStyle(palette.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("Show") { fileTransferStore.reveal(recent) }
                    .buttonStyle(VampSyncMenuButtonStyle(fill: palette.rowHover, ink: palette.primary))
                Button("Done") { dismissedIncomingHistoryID = recent.id }
                    .buttonStyle(VampSyncMenuButtonStyle(fill: palette.rowHover, ink: palette.primary))
            }
            .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
            .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
            VampSyncMenuDivider()
        }
    }

    /// The Network row opens a native menu with the two pairing networks;
    /// Tailscale is offered but disabled while it is down, as before.
    /// The label is `VampSyncMenuRowLabel` so it lays out and hovers like every other row.
    private var networkRow: some View {
        Menu {
            Button { pairingNetwork = .localWiFi } label: {
                Label { Text("Local Wi-Fi") } icon: {
                    menuCheckmark(selected: pairingNetwork == .localWiFi)
                }
            }
            Button { pairingNetwork = .tailscale } label: {
                Label { Text("Tailscale") } icon: {
                    menuCheckmark(selected: pairingNetwork == .tailscale)
                }
            }
            .disabled(tailscaleInfo == nil)
        } label: {
            VampSyncMenuRowLabel(label: "Network", value: networkValue, accessory: .menu, hovered: networkHovering)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { networkHovering = $0 }
        .accessibilityLabel("Network")
        .accessibilityValue(networkValue)
        .accessibilityHint("Pair over Local Wi-Fi or Tailscale")
        .accessibilityIdentifier("sync-pairing-network")
    }

    /// Menu-item checkmark that keeps its column when unselected.
    private func menuCheckmark(selected: Bool) -> some View {
        Image(systemName: "checkmark")
            .font(.system(size: 11, weight: .semibold))
            .opacity(selected ? 1 : 0)
            .accessibilityHidden(true)
    }

    private var networkValue: String {
        pairingNetwork == .tailscale ? "Tailscale" : String(localized: "Local Wi-Fi")
    }

    private var pairedDevicesValue: String {
        trustedPeers.isEmpty ? String(localized: "None") : trustedPeers.count.formatted()
    }

    /// Extra row directly under the header hairline whenever the host is not
    /// Ready: what is happening, with its action on the right.
    private var statusRow: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(statusDetail)
                    .font(VampSyncMenuFont.text(13))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if usesLegacyTokenNotice {
                    Text("This device runs an older app that sends its session key unencrypted. Update Vamp Control or App Stream on it.")
                        .font(VampSyncMenuFont.text(12))
                        .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).attentionInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            statusAction
        }
        .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
        .frame(minHeight: 28)
    }

    /// An app from before the signed key exchange can only show a generic error, so the Mac says
    /// what to do. Goes away once a device connects.
    private func olderAppRow(device: String) -> some View {
        Text("\(device) couldn’t connect because its app is too old. Update Vamp Control or App Stream on it, then connect again.")
            .font(VampSyncMenuFont.text(12))
            .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).attentionInk)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
            .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
    }

    @ViewBuilder private var statusAction: some View {
        switch state {
        case .stopped:
            Button("Start", action: start)
                .buttonStyle(VampSyncMenuButtonStyle(fill: VampSyncMenuPalette(colorScheme: colorScheme).actionFill,
                                                     ink: VampSyncMenuPalette(colorScheme: colorScheme).actionInk))
                .padding(.horizontal, 10)
        case .error:
            Button("Retry", action: restart)
                .buttonStyle(VampSyncMenuButtonStyle(fill: VampSyncMenuPalette(colorScheme: colorScheme).rowHover,
                                                     ink: VampSyncMenuPalette(colorScheme: colorScheme).primary))
                .padding(.horizontal, 10)
        case .permissionMissing:
            Button("Fix") { page = .access }
                .buttonStyle(VampSyncMenuButtonStyle(fill: VampSyncMenuPalette(colorScheme: colorScheme).rowHover,
                                                     ink: VampSyncMenuPalette(colorScheme: colorScheme).primary))
                .padding(.horizontal, 10)
        case .connected, .streaming:
            Button("Stop", action: stop)
                .buttonStyle(VampSyncMenuButtonStyle(fill: VampSyncMenuPalette(colorScheme: colorScheme).rowHover,
                                                     ink: VampSyncMenuPalette(colorScheme: colorScheme).primary))
                .padding(.horizontal, 10)
        case .starting, .ready:
            EmptyView()
        }
    }

    private var usesLegacyTokenNotice: Bool {
        sessionCoordinator.activeClientUsesLegacyToken && isClientAttached
    }

    private var isClientAttached: Bool {
        switch state {
        case .connected, .streaming: true
        default: false
        }
    }

    /// QR tile on the left; title, help and this Mac's fingerprint on the right.
    /// Copy actions live in the context menu on the section and the tile.
    private var pairSection: some View {
        VampSyncMenuPairSection(
            fingerprint: environment.hostIdentity.publicKeyFingerprint,
            notice: pairNotice
        ) {
            if let pairingLink {
                HostBrowserPairingQRCode(
                    pairingURL: pairingLink,
                    accessibilityLabel: String(localized: "QR code for \(VampProductIdentity.streamName) pairing"),
                    size: VampSyncMenuMetrics.qrCode,
                    margin: 0
                )
            } else {
                Image(systemName: "qrcode")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).idle)
                    .frame(width: VampSyncMenuMetrics.qrCode, height: VampSyncMenuMetrics.qrCode)
                    .accessibilityLabel("No pairing code yet")
            }
        }
        .contextMenu { pairActions }
        .help("Right-click to copy the pairing link, address or fingerprint")
    }

    /// Shown in place of the help line: copy feedback for ~1.5 s, or what is
    /// wrong with the network when no address can be handed out.
    private var pairNotice: String? {
        let fingerprint = environment.hostIdentity.publicKeyFingerprint
        if copiedValue == pairingLink { return String(localized: "Pairing link copied") }
        if let pairingAddress, copiedValue == pairingAddress { return String(localized: "Address copied") }
        if copiedValue == fingerprint { return String(localized: "Fingerprint copied") }
        if pairingAddress == nil, pairingNetwork == .tailscale, tailscaleInfo == nil {
            return String(localized: "Tailscale is not connected.")
        }
        return nil
    }

    @ViewBuilder private var pairActions: some View {
        Button("Copy pairing link") {
            if let pairingLink { copy(pairingLink) }
        }
        .disabled(pairingLink == nil)
        Button("Copy address") {
            if let pairingAddress { copy(pairingAddress) }
        }
        .disabled(pairingAddress == nil)
        Button("Copy fingerprint") {
            copy(environment.hostIdentity.publicKeyFingerprint)
        }
        if pairingAddress == nil, pairingNetwork == .tailscale, tailscaleInfo == nil {
            Button("Open Tailscale") { _ = openTailscaleApplication() }
        }
    }

    // MARK: Paired devices page

    private var devicesPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            VampSyncMenuPageHeader(title: "Paired devices", onBack: { page = .home }) {
                if isRefreshing { ProgressView().controlSize(.small) }
            }
            VampSyncMenuDivider()

            if trustedPeers.isEmpty && revokedPeers.isEmpty {
                Text("Your devices will appear here after pairing.")
                    .font(VampSyncMenuFont.text(13))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                    .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
                    .padding(.vertical, 12)
            } else {
                if trustedPeers.isEmpty {
                    Text("Your devices will appear here after pairing.")
                        .font(VampSyncMenuFont.text(13))
                        .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
                        .padding(.vertical, 12)
                }
                ForEach(trustedPeers) { peer in
                    VampSyncMenuDeviceRow(
                        peer: peer,
                        actionTitle: "Revoke",
                        isDestructive: true,
                        action: { confirmRevoke(peer) }
                    )
                    .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
                }
                if !revokedPeers.isEmpty {
                    VampSyncMenuDivider()
                    HStack {
                        Text("Revoked")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .tracking(0.9)
                            .textCase(.uppercase)
                            .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                        Spacer()
                    }
                    .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                    ForEach(revokedPeers) { peer in
                        VampSyncMenuDeviceRow(
                            peer: peer,
                            actionTitle: "Pair again",
                            isDestructive: false,
                            action: { pairAgain(peer) }
                        )
                        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
                    }
                }
            }
        }
    }

    // MARK: Access page

    private var accessPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            VampSyncMenuPageHeader(title: "Access", onBack: { page = .home }) {
                Button(action: { Task { await refresh() } }) {
                    Image(systemName: isRefreshing ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh permission status")
            }
            VampSyncMenuDivider()

            ForEach(Array(statuses.enumerated()), id: \.element.kind) { index, status in
                if index > 0 { VampSyncMenuDivider() }
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(status.localizedTitle)
                            .font(VampSyncMenuFont.text(14))
                            .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).primary)
                        Spacer(minLength: 8)
                        if status.authorizationState == .granted {
                            Text("Allowed")
                                .font(VampSyncMenuFont.text(14))
                                .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                        } else {
                            Button("Open Settings…") {
                                Task { await permissionsViewModel.openSettings(for: status.kind) }
                            }
                            .buttonStyle(.plain)
                            .font(VampSyncMenuFont.text(14))
                            .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                        }
                    }
                    Text(status.kind == .screenRecording
                         ? "Shares your desktop or selected app window."
                         : "Allows touch and keyboard control from your paired device.")
                        .font(VampSyncMenuFont.text(12))
                        .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
                .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
            }

            VampSyncMenuDivider()
            accessToggleRow(
                title: "Open at Login",
                detail: environment.startAtLoginErrorMessage.map { Text($0) } ?? Text("Keeps this Mac reachable after a restart, once you log in."),
                isOn: Binding(
                    get: { environment.startAtLoginEnabled },
                    set: { environment.setStartAtLogin($0) }
                )
            )
            .onAppear { environment.refreshStartAtLoginState() }

            if environment.runtimePolicy.supportsTerminalSessions {
                VampSyncMenuDivider()
                accessToggleRow(
                    title: "Terminal Mode",
                    detail: Text("Allow remote shells, agent prompts, and browser terminal control."),
                    isOn: terminalModeBinding
                )
                .help("Terminal Mode carries over from an older Vamp Host install, so it can be on without anything saying so.")
            }

            if environment.runtimePolicy.supportsRemoteUnlock {
                VampSyncMenuDivider()
                accessToggleRow(
                    title: "Remote Unlock",
                    detail: Text("Let a paired device unlock this Mac with your login password. Passwords are never stored on this Mac."),
                    isOn: $remoteUnlockEnabled
                )
                .vampSyncOnChange(of: remoteUnlockEnabled) { _ in
                    Task { await sessionCoordinator.publishHostStatusUpdate() }
                }
            }

            if ClamshellVirtualDisplayService.isSupported {
                VampSyncMenuDivider()
                accessToggleRow(
                    title: "Lid-Closed Virtual Display",
                    detail: Text("Creates a 1080p HiDPI virtual display and keeps this Mac awake so you can close the lid and keep streaming."),
                    isOn: Binding(
                        get: { environment.clamshellVirtualDisplayEnabled },
                        set: { environment.setClamshellVirtualDisplayEnabled($0) }
                    )
                )
            }

            if !environment.runtimePolicy.isSandboxedDistribution {
                VampSyncMenuDivider()
                VampSyncMenuRow(
                    label: "Virtual display profile",
                    value: (VirtualDisplayProfilePreset(rawValue: virtualDisplayPresetRaw) ?? .widescreen16x9).displayName
                ) {
                    cycleVirtualDisplayPreset()
                }
            }

            if !environment.runtimePolicy.isSandboxedDistribution {
                VampSyncMenuDivider()
                accessToggleRow(
                    title: "File Transfer",
                    detail: Text("Allow paired devices to send and receive files during a session."),
                    isOn: $fileTransferSettings.isEnabled
                )
                if fileTransferSettings.isEnabled {
                    VampSyncMenuDivider()
                    accessToggleRow(
                        title: "Confirm Incoming Files",
                        detail: Text("Ask before saving a file from a paired device. Turn off to save directly."),
                        isOn: $fileTransferSettings.requireConfirmation
                    )
                    VampSyncMenuDivider()
                    VampSyncMenuRow(
                        label: "Save folder",
                        value: fileTransferSettings.effectiveSaveLocationDisplayName
                    ) {
                        Task { @MainActor in
                            await fileTransferSettings.chooseSaveLocation()
                        }
                    }
                }
            }
        }
    }

    // MARK: Connection Diagnostics page

    private var diagnosticsPage: some View {
        let enc = environment.encoderPipeline.encoderDiagnostics
        let latency = environment.frameLatencyTracker.snapshot()
        let activePorts: String = {
            var ports = [
                "\(RemoteDesktopConstants.defaultSignalingPort)",
                "\(RemoteDesktopConstants.defaultTLSSignalingPort) TLS",
                "\(RemoteDesktopConstants.defaultDataPort) Data"
            ]
            if environment.browserControlStatus.running, let browserPort = environment.browserControlStatus.port {
                ports.append("\(browserPort) Web")
            }
            return ports.joined(separator: " · ")
        }()
        let tailscaleText: String = {
            if let info = tailscaleInfo {
                return info.ipAddress
            }
            return String(localized: "Disconnected")
        }()
        let streamText: String = {
            let codec = enc.configuredCodec?.rawValue.uppercased() ?? String(localized: "Idle")
            let fps = framesPerSecond.map { "\($0) fps" } ?? "—"
            return "\(codec) · \(fps)"
        }()
        let latencyText: String = {
            if let stats = latency.captureToEncode {
                return String(format: "p50 %.1f ms · p95 %.1f ms", stats.p50Ms, stats.p95Ms)
            }
            return String(localized: "No samples yet")
        }()

        return VStack(alignment: .leading, spacing: 0) {
            VampSyncMenuPageHeader(title: "Connection diagnostics", onBack: { page = .home }) {
                Button(action: { Task { await refresh() } }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh diagnostics")
            }
            VampSyncMenuDivider()
            diagnosticInfoRow(label: "Active ports", value: activePorts)
            VampSyncMenuDivider()
            diagnosticInfoRow(label: "Tailscale", value: tailscaleText)
            VampSyncMenuDivider()
            diagnosticInfoRow(label: "Codec & rate", value: streamText)
            VampSyncMenuDivider()
            diagnosticInfoRow(label: "Encode latency", value: latencyText)
            VampSyncMenuDivider()
            diagnosticInfoRow(label: "Seen by other devices", value: announcementText)
            VampSyncMenuDivider()
            diagnosticInfoRow(label: "Recent steps", value: recentStepsText)
            VampSyncMenuDivider()
            VampSyncMenuRow(label: "Export support bundle…", value: "JSON") {
                exportSupportBundle()
            }
            if let diagnosticsExportStatus {
                Text(diagnosticsExportStatus)
                    .font(VampSyncMenuFont.text(12))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                    .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
                    .padding(.bottom, 10)
            }
        }
    }

    private var announcementText: String {
        switch environment.discoveryAdvertiserViewModel.status {
        case .advertised: String(localized: "Yes")
        case .starting: String(localized: "Waiting for macOS")
        case .stopped: String(localized: "No")
        case .failed(let message): message
        }
    }

    /// The last few things that happened to connections, newest first. The export has 500.
    private var recentStepsText: String {
        let steps = recentSteps.filter { ["Signaling", "Discovery", "Trust", "Session"].contains($0.category) }.prefix(5)
        guard !steps.isEmpty else { return String(localized: "Nothing yet") }
        return steps.map { "\($0.timestamp.formatted(date: .omitted, time: .standard)) \($0.message)" }.joined(separator: "\n")
    }

    private func diagnosticInfoRow(label: LocalizedStringResource, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(VampSyncMenuFont.text(12))
                .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
            Text(value)
                .font(VampSyncMenuFont.mono(12))
                .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
    }

    private func exportSupportBundle() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "vamp-support-bundle.json"
        panel.allowedContentTypes = [.json]
        onClose()
        panel.begin { response in
            guard response == .OK, let targetURL = panel.url else { return }
            let directory = targetURL.deletingLastPathComponent()
            Task { @MainActor in
                do {
                    let exportedURL = try await environment.exportSupportBundle(to: directory)
                    diagnosticsExportStatus = String(localized: "Saved \(exportedURL.lastPathComponent)")
                    NSWorkspace.shared.activateFileViewerSelecting([exportedURL])
                } catch {
                    diagnosticsExportStatus = String(localized: "Export failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func cycleVirtualDisplayPreset() {
        let selectable = VirtualDisplayProfilePreset.allCases.filter { $0 != .custom }
        guard let current = VirtualDisplayProfilePreset(rawValue: virtualDisplayPresetRaw),
              let index = selectable.firstIndex(of: current) else {
            virtualDisplayPresetRaw = VirtualDisplayProfilePreset.widescreen16x9.rawValue
            return
        }
        let next = selectable[(index + 1) % selectable.count]
        virtualDisplayPresetRaw = next.rawValue
        environment.setClamshellVirtualDisplayPreset(next)
    }

    private var statuses: [FriendlyPermissionStatus] { permissionsViewModel.statuses }

    /// Turning it on lets paired devices run commands as this user, so it is confirmed first
    /// via a modal NSAlert so the transient popover never swallows the prompt.
    private var terminalModeBinding: Binding<Bool> {
        Binding(
            get: { environment.terminalModeEnabled },
            set: { enabled in
                if !enabled {
                    environment.setTerminalModeEnabled(false)
                    return
                }
                DispatchQueue.main.async {
                    activateVampSyncForModalAlert()
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = String(localized: "Turn on Terminal Mode?")
                    alert.informativeText = String(localized: "Paired devices, and the Safari terminal on this Mac's Tailscale address, will be able to open shells and run coding agents as you. Only turn it on if you use them.")
                    alert.addButton(withTitle: String(localized: "Turn On"))
                    alert.addButton(withTitle: String(localized: "Cancel"))
                    if alert.runModal() == .alertFirstButtonReturn {
                        environment.setTerminalModeEnabled(true)
                    }
                }
            }
        )
    }

    private func accessToggleRow(title: LocalizedStringResource, detail: Text, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(VampSyncMenuFont.text(14))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).primary)
                detail
                    .font(VampSyncMenuFont.text(12))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(isOn: isOn) { Text(title) }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .fixedSize()
        }
        .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
    }

    // MARK: Settings menu

    /// Host, access, updates, look, links, quit. The "no relay" line now lives on the website.
    private var settingsMenu: some View {
        Group {
            Section(buildLabel) {
                hostActionRow
            }
            Section("Connections") {
                if environment.runtimePolicy.supportsTerminalSessions {
                    Toggle(isOn: terminalModeBinding) {
                        Label("Terminal Mode", systemImage: "terminal")
                        Text("Safari terminal and Chat")
                    }
                }
                Toggle(isOn: $allowLegacyClients) {
                    Label("Allow Older Vamp Apps", systemImage: "clock.arrow.circlepath")
                    Text("Accepts an unsealed token")
                }
                Toggle(isOn: Binding(
                    get: { streamsAt120 && StreamFrameRate.hasFastScreen },
                    set: { value in
                        streamsAt120 = value
                        Task { await sessionCoordinator.frameRatePreferenceChanged() }
                    }
                )) {
                    Label("120 fps", systemImage: "gauge.with.dots.needle.67percent")
                    Text(StreamFrameRate.hasFastScreen ? "Smoother motion, more power and network" : "Needs a 120 Hz screen on this Mac")
                }
                .disabled(!StreamFrameRate.hasFastScreen)
            }
            Section("Updates") {
                Button {
                    onClose()
                    updater.checkForUpdates()
                } label: {
                    Label(VampSyncUpdater.usesStoreUpdates ? "App Store Updates…" : "Check for Updates…", systemImage: "arrow.down.circle")
                }
                .disabled(!updater.canCheckForUpdates)
                if !VampSyncUpdater.usesStoreUpdates {
                    Toggle(isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: updater.setAutomaticallyChecksForUpdates
                    )) { Label("Check Automatically", systemImage: "calendar") }
                }
            }
            Section("Appearance") { appearancePicker }
            Section {
                Link(destination: VampProductLinks.syncEditions) { Label("Compare Editions", systemImage: "square.on.square") }
                Link(destination: VampProductLinks.privacy) { Label("Privacy Policy", systemImage: "lock.shield") }
                Link(destination: VampProductLinks.support) { Label("Support", systemImage: "questionmark.circle") }
            }
            Button { NSApp.terminate(nil) } label: { Label("Quit \(VampProductIdentity.syncName)", systemImage: "power") }
        }
        .labelStyle(.titleAndIcon)
        .tint(.primary)
    }

    /// The host's own actions as one icon row, the same shape as the session tools menu in Vamp Control.
    @ViewBuilder private var hostActionRow: some View {
        let group = ControlGroup {
            Button { isRuntimeActive ? stop() : start() } label: {
                Label(isRuntimeActive ? "Stop Host" : "Start Host", systemImage: isRuntimeActive ? "stop.fill" : "play.fill")
            }
            Button { restart() } label: { Label("Restart Host", systemImage: "arrow.clockwise") }
            Button { Task { await refresh() } } label: { Label("Refresh Status", systemImage: "dot.radiowaves.left.and.right") }
            Button { page = .access } label: { Label("Access…", systemImage: "hand.raised") }
            Button { page = .diagnostics } label: { Label("Diagnostics…", systemImage: "stethoscope") }
        }
        if #available(macOS 14.0, *) { group.controlGroupStyle(.palette) } else { group }
    }

    /// Three icons in a row, as on iPhone; a plain list before macOS 14.
    @ViewBuilder private var appearancePicker: some View {
        let picker = Picker("Appearance", selection: $appearance) {
            ForEach(VampSyncAppearance.allCases) { option in
                Label { Text(option.title) } icon: { Image(systemName: option.systemImage) }.tag(option)
            }
        }
        if #available(macOS 14.0, *) { picker.pickerStyle(.palette) } else { picker.pickerStyle(.inline) }
    }

    /// Short version for the Settings row hint, e.g. "4.0.0 · 98".
    private var versionKey: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) · \(build)"
    }

    private var buildLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return String(localized: "v\(version) · build \(build) · \(trustedPeers.count) trusted")
    }

    // MARK: Status presentation

    private var statusLabel: LocalizedStringResource {
        switch state {
        case .ready: "Ready"
        case .connected: "Connected"
        case .streaming: "Live"
        case .starting: "Starting"
        case .stopped: "Offline"
        case .permissionMissing, .error: "Setup needed"
        }
    }

    private var statusTone: VampSyncMenuStatusTone {
        switch state {
        case .ready, .connected, .streaming: .live
        case .permissionMissing, .error: .attention
        case .stopped, .starting: .idle
        }
    }

    private var statusDetail: String {
        // No network name here: Tailscale running does not mean this device came in through it.
        let rate = framesPerSecond.map { " · \($0) fps" } ?? ""
        switch state {
        case .ready: return String(localized: "Ready")
        case .stopped: return String(localized: "Offline")
        case .starting: return String(localized: "Starting…")
        case .connected(let client): return client + rate
        case .streaming(let application, let client): return "\(client) · \(application)\(rate)"
        case .permissionMissing(let permission): return String(localized: "\(permission) required")
        case .error(let message): return message
        }
    }

    private var state: VampSyncCompanionState {
        if sessionCoordinator.phase == .error {
            return .error(sessionCoordinator.errorMessage ?? String(localized: "\(VampProductIdentity.syncName) could not start."))
        }
        if let application = sessionCoordinator.activeApplicationName {
            return .streaming(
                application: application,
                client: sessionCoordinator.connectedClientName ?? "\(VampProductIdentity.streamName)"
            )
        }
        if sessionCoordinator.phase == .streaming {
            return .connected(client: sessionCoordinator.connectedClientName ?? "\(VampProductIdentity.streamName)")
        }
        if let blocker = permissionsViewModel.blockers.first {
            return .permissionMissing(blocker.localizedTitle)
        }
        switch sessionCoordinator.phase {
        case .idle: return .stopped
        case .advertising, .awaitingClient: return .ready
        default: return .starting
        }
    }

    private var isRuntimeActive: Bool {
        sessionCoordinator.phase != .idle && sessionCoordinator.phase != .error
    }

    private var pairingAddress: String? {
        guard isRuntimeActive else { return nil }
        return HostPairingAddress.make(network: pairingNetwork,
                                       localIPv4: localIPv4AddressForPairing(),
                                       tailscaleIPv4: tailscaleInfo?.ipAddress,
                                       port: RemoteDesktopConstants.defaultSignalingPort)
    }

    private var pairingLink: String? {
        guard let pairingAddress else { return nil }
        return VampHostPairingLink.make(
            address: pairingAddress,
            displayName: environment.hostIdentity.displayName,
            fingerprint: environment.hostIdentity.publicKeyFingerprint
        )
    }

    // MARK: Actions

    private func start() {
        guard !(ageGate.isPendingInitialCheck || ageGate.isBlocked) else { return }
        Task { await environment.startRuntimeIfNeeded() }
    }

    private func confirmEndingClient(restarting: Bool, onConfirm: @escaping () -> Void) {
        guard sessionCoordinator.connectedClientName != nil else {
            onConfirm()
            return
        }
        let hasTerminals = environment.runtimePolicy.supportsTerminalSessions && environment.terminalModeEnabled
        DispatchQueue.main.async {
            activateVampSyncForModalAlert()
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = restarting ? String(localized: "Restart Vamp Sync?") : String(localized: "Stop Vamp Sync?")
            alert.informativeText = hasTerminals
                ? String(localized: "The connected device will be disconnected, and any running terminal sessions or agents will exit.")
                : String(localized: "The connected device will be disconnected.")
            alert.addButton(withTitle: restarting ? String(localized: "Restart Host") : String(localized: "Stop Host"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.runModal() == .alertFirstButtonReturn {
                onConfirm()
            }
        }
    }

    /// Stopping or restarting while a client is connected ends its session; confirm via NSAlert
    /// deferred off the popover/menu interaction so the dialog never stalls or hides behind windows.
    private func stop() {
        confirmEndingClient(restarting: false) {
            Task { await environment.stopRuntime() }
        }
    }

    private func restart() {
        guard !(ageGate.isPendingInitialCheck || ageGate.isBlocked) else { return }
        confirmEndingClient(restarting: true) {
            Task {
                await environment.stopRuntime()
                await environment.startRuntimeIfNeeded()
            }
        }
    }

    private func confirmRevoke(_ peer: TrustedPeer) {
        DispatchQueue.main.async {
            activateVampSyncForModalAlert()
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Revoke \(peer.displayName)?")
            alert.informativeText = String(localized: "It is disconnected now and must be approved again before it can reconnect.")
            alert.addButton(withTitle: String(localized: "Revoke"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            revoke(peer)
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedValue = value
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedValue == value { copiedValue = nil }
        }
    }

    private func refresh() async {
        recentSteps = await environment.eventLogStore.recentItems(limit: 60)
        await permissionsViewModel.refresh(requestOSPromptIfNeeded: false)
        await refreshPeers()
        let snapshot = await Task.detached(priority: .utility) {
            getTailscaleDetectionSnapshot()
        }.value
        guard !Task.isCancelled else { return }
        tailscaleInfo = snapshot.info
        if !hasRefreshedPairingNetwork {
            hasRefreshedPairingNetwork = true
            if localIPv4AddressForPairing() == nil, snapshot.info != nil {
                pairingNetwork = .tailscale
            }
        }
        await environment.discoveryAdvertiserViewModel.updateTailscaleIdentity(
            hostname: snapshot.info?.dnsName,
            ip: snapshot.info?.ipAddress
        )
    }

    private func refreshPeers() async {
        isRefreshing = true
        defer { isRefreshing = false }
        if let store = environment.trustedPeerStore as? PersistentTrustedPeerStore,
           let peers = try? await store.allPeers() {
            trustedPeers = peers.filter { !$0.isRevoked }
            revokedPeers = peers.filter(\.isRevoked)
        } else {
            trustedPeers = (try? await environment.trustedPeerStore.trustedPeers()) ?? []
            revokedPeers = []
        }
    }

    private func revoke(_ peer: TrustedPeer) {
        Task {
            do {
                try await sessionCoordinator.revokePeer(peer, store: environment.trustedPeerStore)
                await refreshPeers()
            } catch {
                deviceManagementError = String(localized: "Could not revoke this device: \(error.localizedDescription)")
            }
        }
    }

    private func pairAgain(_ peer: TrustedPeer) {
        Task {
            guard let store = environment.trustedPeerStore as? PersistentTrustedPeerStore else { return }
            do {
                try await store.removePeer(id: peer.id)
                await refreshPeers()
            } catch {
                deviceManagementError = String(localized: "Could not reset this device for pairing: \(error.localizedDescription)")
            }
        }
    }

    /// The previous sample lives in locals: as `@State` it rewrote two properties every second
    /// and re-rendered the whole panel (QR code included) even with nothing streaming.
    private func sampleStreamingRate() async {
        var previous: (count: UInt64, at: Date)?
        while !Task.isCancelled {
            let count = environment.streamingCoordinator.streamDiagnostics.framesSent
            let now = Date()
            if let previous {
                let elapsed = max(now.timeIntervalSince(previous.at), 0.1)
                let delta = count >= previous.count ? count - previous.count : 0
                let fps = max(0, Int((Double(delta) / elapsed).rounded()))
                if fps != framesPerSecond { framesPerSecond = fps }
            }
            previous = (count, now)
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

/// Pushed-page header: back chevron, title, optional trailing control.
private struct VampSyncMenuPageHeader<Trailing: View>: View {
    let title: LocalizedStringResource
    let onBack: () -> Void
    @ViewBuilder let trailing: Trailing
    @Environment(\.colorScheme) private var colorScheme

    init(
        title: LocalizedStringResource,
        onBack: @escaping () -> Void,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.onBack = onBack
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Back")
            Text(title)
                .font(VampSyncMenuFont.text(14, .semibold))
                .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).primary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.vertical, VampSyncMenuMetrics.headerPaddingV)
        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
    }
}

extension VampSyncMenuPageHeader where Trailing == EmptyView {
    init(title: LocalizedStringResource, onBack: @escaping () -> Void) {
        self.init(title: title, onBack: onBack) { EmptyView() }
    }
}

/// One trusted or revoked device, in the menu row language. The action keeps
/// its confirmation: revoking is destructive, pairing again resets the record.
private struct VampSyncMenuDeviceRow: View {
    let peer: TrustedPeer
    let actionTitle: LocalizedStringResource
    let isDestructive: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.displayName)
                    .font(VampSyncMenuFont.text(14, .semibold))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).primary)
                    .lineLimit(1)
                Text(vampSyncMenuLeftToRight(peer.fingerprint))
                    .font(VampSyncMenuFont.mono(11))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .environment(\.layoutDirection, .leftToRight)
            }
            Spacer(minLength: 8)
            Button(action: action) { Text(actionTitle).fixedSize() }
                .buttonStyle(.plain)
                .font(VampSyncMenuFont.text(13))
                .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(VampSyncMenuPalette(colorScheme: colorScheme).rowHover))
            .opacity(isDestructive ? 1 : 0.75)
        }
        .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
        .frame(minHeight: 28)
        .accessibilityElement(children: .contain)
    }
}

/// Brings the menu-bar host to the foreground before running a modal NSAlert.
@MainActor
private func activateVampSyncForModalAlert() {
    if #available(macOS 14.0, *) {
        NSApp.activate()
    } else {
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// First usable IPv4 address on an up interface, preferring Wi-Fi and Ethernet.
private func localIPv4AddressForPairing() -> String? {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }

    for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
        guard let socketAddress = ptr.pointee.ifa_addr else { continue }
        guard socketAddress.pointee.sa_family == UInt8(AF_INET) else { continue }
        let flags = Int32(ptr.pointee.ifa_flags)
        guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
        let interfaceName = String(cString: ptr.pointee.ifa_name)

        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(socketAddress.pointee.sa_len)
        guard getnameinfo(socketAddress, length, &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 else {
            continue
        }
        let address = String(cString: hostname)
        // 169.254/16 is what an interface assigns itself with no network; a QR pointing there
        // can never connect.
        guard !address.hasPrefix("169.254.") else { continue }
        if interfaceName.hasPrefix("en") { return address }
    }
    return nil
}
#endif
