#if VAMP_MINI_HOST && os(macOS)
import AppKit
import Combine
import Darwin
import SwiftUI
import SharedModels
import SharedUtilities
import Permissions

/// The store edition updates Vamp Host in its existing sandbox and retains its
/// identity and peer list. The website edition keeps its separate Sync identity.
private enum VampMiniHostStorage {
    #if VAMP_APP_STORE
    static let identityTag = "com.remotedesktop.host.p256"
    #else
    // The website edition is the old Vamp Host's successor on the same bundle ID, so it keeps that identity.
    static let identityTag = "com.remotedesktop.host.p256"
    #endif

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
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        guard let existingData = try? Data(contentsOf: targetFile),
              let miniData = try? Data(contentsOf: legacyMiniFile),
              var merged = try? decoder.decode([TrustedPeer].self, from: existingData),
              let miniPeers = try? decoder.decode([TrustedPeer].self, from: miniData) else {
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
    private var permissionObserver: AnyCancellable?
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

    private func startRuntimeWhenReady(attempt: Int) {
        if let environment = HostAppEnvironment.shared {
            installStatusItemIfNeeded(environment: environment)
            Task { @MainActor in
                await environment.startRuntimeIfNeeded()
            }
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
                self?.popover?.behavior = prompt == nil ? .transient : .semitransient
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
        updateStatusItem()
    }

    private func statusImage(for phase: HostSessionCoordinator.SessionPhase) -> NSImage? {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            NSColor.black.setFill()
            let path = VampSyncMark().path(in: rect.insetBy(dx: 1.4, dy: 1.2))
            context.addPath(path.cgPath)
            context.fillPath(using: .evenOdd)
            return true
        }
        image.accessibilityDescription = phase == .error ? "\(VampProductIdentity.syncName) needs attention" : "\(VampProductIdentity.syncName)"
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
        } else if environment.pendingTrustPrompt != nil {
            dotState = .approval
        } else if environment.sessionCoordinator.phase == .streaming {
            dotState = .streaming
        } else {
            dotState = .none
        }
        statusDotView?.state = dotState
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

        // NSPopover owns one or more bezel/container views outside the hosting
        // view. Clear their layer fills too; otherwise that system gray remains
        // visible behind every SwiftUI glass surface.
        clearOpaqueLayerBackgrounds(in: window.contentView)
        DispatchQueue.main.async { [weak self] in
            self?.clearOpaqueLayerBackgrounds(in: window.contentView)
        }
    }

    private func clearOpaqueLayerBackgrounds(in view: NSView?) {
        guard let view else { return }
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.subviews.forEach { clearOpaqueLayerBackgrounds(in: $0) }
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu(title: "\(VampProductIdentity.syncName)")
        addMenuItem("Open \(VampProductIdentity.syncName)", action: #selector(openPopover), to: menu)

        let status = NSMenuItem(title: "Status: \(statusMenuTitle)", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        addMenuItem(isRuntimeActive ? "Stop Host" : "Start Host", action: #selector(toggleRuntime), to: menu)
        addMenuItem("Restart Host", action: #selector(restartRuntime), to: menu)
        menu.addItem(.separator())

        addMenuItem("Copy Pairing Address", action: #selector(copyPairingAddress), to: menu)
        addMenuItem("Copy Host Fingerprint", action: #selector(copyHostFingerprint), to: menu)
        menu.addItem(.separator())

        addMenuItem("Screen Recording Settings…", action: #selector(openScreenRecordingSettings), to: menu)
        #if VAMP_APP_STORE
        addMenuItem("Get the Full-Control Website Edition…", action: #selector(openWebsiteEdition), to: menu)
        #endif
        if environment?.runtimePolicy.canRequestAccessibilityPermission == true {
            addMenuItem("Accessibility Settings…", action: #selector(openAccessibilitySettings), to: menu)
        }
        // Terminal Mode is carried over from an older Vamp Host install, so it can be on without
        // anything in this app saying so. Show it, and let it be switched.
        if environment?.runtimePolicy.supportsTerminalSessions == true {
            let terminalMode = NSMenuItem(
                title: "Terminal Mode (Safari terminal and Chat)",
                action: #selector(toggleTerminalMode),
                keyEquivalent: ""
            )
            terminalMode.target = self
            terminalMode.state = environment?.terminalModeEnabled == true ? .on : .off
            menu.addItem(terminalMode)
        }
        // Apps that predate the signed key exchange send their session token unsealed. Accepted by
        // default so no installed app stops working; switch off once every device is updated.
        let olderApps = NSMenuItem(
            title: "Allow Older Vamp Apps (unsealed token)",
            action: #selector(toggleLegacyClients),
            keyEquivalent: ""
        )
        olderApps.target = self
        olderApps.state = HostSessionTokenPolicy.acceptsLegacyPlaintextToken ? .on : .off
        menu.addItem(olderApps)
        menu.addItem(.separator())

        let checkForUpdates = NSMenuItem(title: VampSyncUpdater.usesStoreUpdates ? "App Store Updates…" : "Check for Updates…", action: #selector(checkForUpdatesFromMenu), keyEquivalent: "")
        checkForUpdates.target = self
        menu.addItem(checkForUpdates)
        menu.addItem(.separator())

        addMenuItem("Quit \(VampProductIdentity.syncName)", action: #selector(quitApp), keyEquivalent: "q", to: menu)
        return menu
    }

    private func addMenuItem(
        _ title: String,
        action: Selector,
        keyEquivalent: String = "",
        to menu: NSMenu
    ) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        menu.addItem(item)
    }

    private var isRuntimeActive: Bool {
        guard let phase = environment?.sessionCoordinator.phase else { return false }
        return phase != .idle && phase != .error
    }

    private var statusMenuTitle: String {
        guard let environment else { return "Starting" }
        if environment.pendingTrustPrompt != nil { return "Pairing approval required" }
        if let blocker = environment.permissionsViewModel.blockers.first { return "\(blocker.title) required" }
        switch environment.sessionCoordinator.phase {
        case .streaming: return "Connected"
        case .advertising, .awaitingClient: return "Ready"
        case .error: return "Needs attention"
        case .idle: return "Stopped"
        default: return "Starting"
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

    @objc private func toggleRuntime() {
        guard let environment else { return }
        if isRuntimeActive, !confirmEndingClientSession(verb: "Stop") { return }
        Task {
            if isRuntimeActive {
                await environment.stopRuntime()
            } else {
                await environment.startRuntimeIfNeeded()
            }
        }
    }

    @objc private func restartRuntime() {
        guard let environment else { return }
        guard confirmEndingClientSession(verb: "Restart") else { return }
        Task {
            await environment.stopRuntime()
            await environment.startRuntimeIfNeeded()
        }
    }

    /// Stopping or restarting while a device is connected ends its session, so ask first.
    private func confirmEndingClientSession(verb: String) -> Bool {
        guard let environment, environment.sessionCoordinator.connectedClientName != nil else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(verb) Vamp Sync?"
        alert.informativeText = "The connected device will be disconnected."
        alert.addButton(withTitle: verb)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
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
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Turn on Terminal Mode?"
        alert.informativeText = "Paired devices, and the Safari terminal on this Mac's Tailscale address, will be able to open shells and run coding agents as you. Only turn it on if you use them."
        alert.addButton(withTitle: "Turn On")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        environment.setTerminalModeEnabled(true)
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
            return isRuntimeActive && localIPv4AddressForPairing() != nil
        }
        return true
    }

    private func closePopover() {
        popover?.performClose(nil)
    }
}

private enum VampSyncAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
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

/// Window with two fang notches. The same silhouette is the menu-bar template
/// and the panel mark — never the full-color landscape app icon.
private struct VampSyncMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let frame = rect.insetBy(dx: rect.width * 0.10, dy: rect.height * 0.06)
        let fangHeight = rect.height * 0.16
        let window = CGRect(
            x: frame.minX,
            y: frame.minY,
            width: frame.width,
            height: max(frame.height - fangHeight * 0.72, frame.height * 0.72)
        )
        let radius = min(window.width, window.height) * 0.16
        let line = max(1.55, min(window.width, window.height) * 0.11)

        path.addRoundedRect(in: window, cornerSize: CGSize(width: radius, height: radius))

        let hole = window.insetBy(dx: line, dy: line)
        let holeRadius = max(1, radius - line * 0.55)
        path.addRoundedRect(in: hole, cornerSize: CGSize(width: holeRadius, height: holeRadius))

        let barHeight = max(1.3, line * 0.68)
        path.addRect(CGRect(x: hole.minX, y: hole.minY, width: hole.width, height: barHeight))

        let fangWidth = window.width * 0.16
        let baseY = window.maxY - line * 0.10
        for centerX in [window.midX - fangWidth * 0.72, window.midX + fangWidth * 0.72] {
            path.move(to: CGPoint(x: centerX - fangWidth * 0.5, y: baseY))
            path.addLine(to: CGPoint(x: centerX, y: baseY + fangHeight))
            path.addLine(to: CGPoint(x: centerX + fangWidth * 0.5, y: baseY))
            path.closeSubpath()
        }
        return path
    }
}

private struct VampMiniHostMark: View {
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    /// The brand tile is dark in both appearances, like the app icon.
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        ZStack {
            shape
                .fill(LinearGradient(colors: [Color(red: 0.149, green: 0.153, blue: 0.18),
                                              Color(red: 0.067, green: 0.071, blue: 0.086)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay { shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6) }
                .overlay(alignment: .top) {
                    shape.strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                        .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
                }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.22), radius: size * 0.2, y: size * 0.08)
            VampSyncMark()
                .fill(Color(red: 0.953, green: 0.953, blue: 0.96), style: FillStyle(eoFill: true))
                .padding(size * 0.2)
        }
        .frame(width: size, height: size)
        .accessibilityLabel("\(VampProductIdentity.syncName)")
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

// MARK: - Assistant-style Vamp Sync surface

/// One calm host surface, matching Vamp Assistant's Remote Sessions model:
/// listener state, pairing, permissions, and trusted devices live in a single
/// scroll instead of competing status/device/access dashboards.
private enum VampSyncCompanionDesign {
    static let width: CGFloat = 420
    /// Starting size only. The popover then tracks its content — see
    /// `scrollHeight`. It used to be a hard 680pt whatever was on screen, which
    /// left a third of the panel empty whenever the host was idle.
    static let height: CGFloat = 480
    /// Below this the panel looks broken rather than compact.
    static let minScrollHeight: CGFloat = 150
    /// Above this the scroller takes over, so the popover never outgrows a
    /// laptop screen when a long device list is showing.
    static let maxScrollHeight: CGFloat = 560
    static let inset: CGFloat = 20
    static let radius: CGFloat = 18
}

/// Height of the popover's scrolling content, so the panel can size to it.
private struct VampSyncCompanionContentHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct VampSyncCompanionPalette {
    let colorScheme: ColorScheme

    private var dark: Bool { colorScheme == .dark }
    var background: Color { dark ? Color(red: 0.075, green: 0.075, blue: 0.085) : Color(red: 0.96, green: 0.955, blue: 0.97) }
    var surface: Color { dark ? Color.white.opacity(0.035) : Color.white.opacity(0.72) }
    var raised: Color { dark ? Color.white.opacity(0.06) : Color.white.opacity(0.92) }
    var border: Color { dark ? Color.white.opacity(0.09) : Color.black.opacity(0.075) }
    var primary: Color { dark ? Color.white.opacity(0.96) : Color.black.opacity(0.88) }
    var secondary: Color { dark ? Color.white.opacity(0.70) : Color.black.opacity(0.62) }
    /// Meta labels. Still 4.5:1 on the panel in both appearances.
    var tertiary: Color { dark ? Color.white.opacity(0.58) : Color.black.opacity(0.56) }
    /// The one Vamp accent: the single primary action on a screen, nothing else.
    var crimson: Color { Color(red: 0.82, green: 0.18, blue: 0.34) }
    /// Crimson as text or icon ink, readable on the panel in both appearances.
    var crimsonInk: Color { dark ? Color(red: 1.0, green: 0.64, blue: 0.72) : Color(red: 0.70, green: 0.13, blue: 0.29) }
    var live: Color { Color(red: 0.20, green: 0.83, blue: 0.60) }
    var attention: Color { Color(red: 0.98, green: 0.75, blue: 0.14) }
    var idle: Color { dark ? Color.white.opacity(0.38) : Color.black.opacity(0.32) }
    var accent: Color { crimsonInk }
}

/// Luminari is the Vamp wordmark face. It ships with macOS, but resolve it
/// explicitly so a missing face falls back on purpose, not silently.
private func vampSyncWordmarkFont(size: CGFloat) -> Font {
    for name in ["Luminari", "Trattatello"] where NSFont(name: name, size: size) != nil {
        return .custom(name, fixedSize: size)
    }
    return .system(size: size, weight: .semibold, design: .serif)
}

/// Monospaced small-caps meta label: card headings, eyebrows, metric names.
private struct VampSyncMetaLabel: View {
    let text: String
    var color: Color?
    @Environment(\.colorScheme) private var colorScheme

    init(_ text: String, color: Color? = nil) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .tracking(0.9)
            .textCase(.uppercase)
            .foregroundStyle(color ?? VampSyncCompanionPalette(colorScheme: colorScheme).tertiary)
    }
}

/// Compact capsules. Crimson is only for the one primary action; the light
/// capsule is for promotions; `end` is for stopping, rejecting and revoking.
private struct VampSyncCapsuleButtonStyle: ButtonStyle {
    enum Kind { case primary, light, secondary, quiet, end }
    let kind: Kind
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let palette = VampSyncCompanionPalette(colorScheme: colorScheme)
        let dark = colorScheme == .dark
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, kind == .quiet ? 6 : 12)
            .frame(minHeight: 26)
            .foregroundStyle(foreground(palette))
            .background {
                switch kind {
                case .primary: Capsule().fill(palette.crimson)
                case .light: Capsule().fill(Color(red: 0.953, green: 0.953, blue: 0.96))
                case .secondary: Capsule().fill(palette.primary.opacity(dark ? 0.09 : 0.06))
                case .quiet: Color.clear
                case .end: Capsule().fill(palette.crimson.opacity(dark ? 0.18 : 0.10))
                }
            }
            .overlay {
                switch kind {
                case .secondary: Capsule().strokeBorder(palette.border, lineWidth: 0.6)
                case .light: Capsule().strokeBorder(Color.black.opacity(dark ? 0 : 0.10), lineWidth: 0.6)
                case .end: Capsule().strokeBorder(palette.crimson.opacity(0.5), lineWidth: 0.6)
                default: EmptyView()
                }
            }
            .shadow(color: kind == .primary ? palette.crimson.opacity(0.35) : .clear, radius: 8, y: 3)
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1) : 0.45)
    }

    private func foreground(_ palette: VampSyncCompanionPalette) -> Color {
        switch kind {
        case .primary: .white
        case .light: Color(red: 0.07, green: 0.07, blue: 0.086)
        case .secondary: palette.primary
        case .quiet: palette.secondary
        case .end: palette.crimsonInk
        }
    }
}

/// Status reads in mono text; colour lives only in the dot.
private struct VampSyncStatusPill: View {
    let text: String
    let color: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = VampSyncCompanionPalette(colorScheme: colorScheme)
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
                .background(Circle().fill(color.opacity(0.22)).frame(width: 12, height: 12))
            Text(text)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .tracking(0.8)
                .textCase(.uppercase)
                .foregroundStyle(palette.secondary)
        }
        .padding(.horizontal, 9)
        .frame(height: 22)
        .background(Capsule().fill(palette.primary.opacity(colorScheme == .dark ? 0.06 : 0.05)))
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.6))
        .accessibilityElement(children: .combine)
    }
}

/// Splits a fingerprint into four-character groups. Display only: copying and
/// verification always use the complete original string.
private func vampSyncFingerprintChunks(_ fingerprint: String) -> [String] {
    let characters = Array(fingerprint)
    return stride(from: 0, to: characters.count, by: 4).map {
        String(characters[$0..<min($0 + 4, characters.count)])
    }
}

/// The whole fingerprint as a grid of mono chunks. Large on approval, small for this Mac's own code.
private struct VampSyncFingerprintGrid: View {
    let fingerprint: String
    let columns: Int
    let large: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = VampSyncCompanionPalette(colorScheme: colorScheme)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: large ? 6 : 5), count: columns),
                  spacing: large ? 6 : 5) {
            ForEach(Array(vampSyncFingerprintChunks(fingerprint).enumerated()), id: \.offset) { _, chunk in
                Text(chunk)
                    .font(.system(size: large ? 15 : 11.5, weight: .semibold, design: .monospaced))
                    .tracking(large ? 0.9 : 0.3)
                    .foregroundStyle(large ? palette.primary : palette.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: large ? 34 : 22)
                    .background(RoundedRectangle(cornerRadius: large ? 9 : 6, style: .continuous)
                        .fill(palette.primary.opacity(colorScheme == .dark ? 0.07 : 0.05)))
                    .overlay(RoundedRectangle(cornerRadius: large ? 9 : 6, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 0.6))
            }
        }
        .textSelection(.enabled)
    }
}

/// A small rounded tile holding an SF Symbol, for rows and status.
private struct VampSyncIconTile: View {
    let systemImage: String
    var tint: Color?
    var size: CGFloat = 28
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = VampSyncCompanionPalette(colorScheme: colorScheme)
        Image(systemName: systemImage)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(tint ?? palette.secondary)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.29, style: .continuous)
                .fill((tint ?? palette.primary).opacity(tint == nil ? (colorScheme == .dark ? 0.08 : 0.06) : 0.14)))
            .overlay(RoundedRectangle(cornerRadius: size * 0.29, style: .continuous)
                .strokeBorder((tint ?? palette.primary).opacity(tint == nil ? 0.10 : 0.30), lineWidth: 0.6))
            .accessibilityHidden(true)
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

private struct VampSyncCompanionPopover: View {
    @ObservedObject var environment: HostAppEnvironment
    let updater: VampSyncUpdater
    @ObservedObject private var permissionsViewModel: HostPermissionsViewModel
    @ObservedObject private var sessionCoordinator: HostSessionCoordinator
    let onClose: () -> Void

    @State private var trustedPeers: [TrustedPeer] = []
    @State private var revokedPeers: [TrustedPeer] = []
    @State private var isRefreshing = false
    @State private var tailscaleInfo: TailscaleConnectionInfo?
    @State private var pairingNetwork = HostPairingAddress.Network.localWiFi
    @State private var hasRefreshedPairingNetwork = false
    @State private var copiedValue: String?
    @State private var deviceManagementError: String?
    @State private var peerToRevoke: TrustedPeer?
    /// A stop or restart that would end a live client session, waiting for confirmation.
    @State private var pendingHostAction: PendingHostAction?
    @State private var framesPerSecond: Int?
    @State private var contentHeight: CGFloat = 0
    @AppStorage("vampSyncAppearance") private var appearance = VampSyncAppearance.system
    @AppStorage("host.remoteUnlock.enabled") private var remoteUnlockEnabled = false

    /// The panel is as tall as what it is showing, clamped to the current display's visible height.
    private var scrollHeight: CGFloat {
        let screenCap = max(
            VampSyncCompanionDesign.minScrollHeight,
            (NSScreen.main?.visibleFrame.height ?? 800) - 200
        )
        let maxHeight = min(VampSyncCompanionDesign.maxScrollHeight, screenCap)
        return min(
            max(contentHeight, VampSyncCompanionDesign.minScrollHeight),
            maxHeight
        )
    }

    init(environment: HostAppEnvironment, updater: VampSyncUpdater, onClose: @escaping () -> Void) {
        self.environment = environment
        self.updater = updater
        self.onClose = onClose
        _permissionsViewModel = ObservedObject(wrappedValue: environment.permissionsViewModel)
        _sessionCoordinator = ObservedObject(wrappedValue: environment.sessionCoordinator)
    }

    var body: some View {
        VStack(spacing: 0) {
            VampSyncCompanionHeader(
                state: state,
                onClose: onClose
            )

            ScrollViewReader { scrollProxy in
                ScrollView {
                    // Not lazy: this is a small set of cards, and a LazyVStack only
                    // reports the height of what it has already realised — which is
                    // exactly the measurement this panel sizes itself from.
                    VStack(alignment: .leading, spacing: 12) {
                        if let prompt = environment.pendingTrustPrompt {
                            VampSyncCompanionApprovalCard(
                                prompt: prompt,
                                onReject: {
                                    guard environment.pendingTrustPrompt?.id == prompt.id else { return }
                                    environment.resolveTrustPrompt(approved: false)
                                },
                                onApprove: {
                                    guard environment.pendingTrustPrompt?.id == prompt.id else { return }
                                    _ = environment.resolveTrustPrompt(approved: true, matchingFingerprint: prompt.fingerprint)
                                }
                            )
                            .id(prompt.id)
                        }

                        // Ready is already stated in the header. Reserve a separate
                        // card for an active stream, a transition, or needed action.
                        if state != .ready {
                            VampSyncCompanionStatusCard(
                                state: state,
                                framesPerSecond: activeFrameRate,
                                linkName: tailscaleInfo == nil ? "Private LAN" : "Tailscale",
                                usesLegacyToken: sessionCoordinator.activeClientUsesLegacyToken,
                                onStart: start,
                                onStop: stop,
                                onRetry: restart
                            )
                        }

                        if isRuntimeActive {
                            VampSyncCompanionPairingCard(
                                network: $pairingNetwork,
                                tailscaleAvailable: tailscaleInfo != nil,
                                pairingLink: pairingLink,
                                pairingAddress: pairingAddress,
                                fingerprint: environment.hostIdentity.publicKeyFingerprint,
                                copiedValue: copiedValue,
                                onCopy: copy
                            )
                        }

                        #if VAMP_APP_STORE
                        VampSyncWebsiteEditionCard()
                        #endif

                        VampSyncCompanionAccessCard(
                            supportsRemoteUnlock: environment.runtimePolicy.supportsRemoteUnlock,
                            supportsTerminalSessions: environment.runtimePolicy.supportsTerminalSessions,
                            terminalModeEnabled: Binding(
                                get: { environment.terminalModeEnabled },
                                set: { environment.setTerminalModeEnabled($0) }
                            ),
                            statuses: permissionsViewModel.statuses,
                            remoteUnlockEnabled: $remoteUnlockEnabled,
                            isRefreshing: permissionsViewModel.isRefreshing,
                            onRefresh: { Task { await refresh() } },
                            onOpenSettings: { kind in
                                Task { await permissionsViewModel.openSettings(for: kind) }
                            }
                        )

                        VampSyncCompanionDevicesCard(
                            trustedPeers: trustedPeers,
                            revokedPeers: revokedPeers,
                            isRefreshing: isRefreshing,
                            onRevoke: { peerToRevoke = $0 },
                            onPairAgain: pairAgain
                        )
                    }
                    .padding(.horizontal, VampSyncCompanionDesign.inset)
                    .padding(.bottom, 18)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: VampSyncCompanionContentHeight.self,
                                value: proxy.size.height
                            )
                        }
                    }
                }
                .onChange(of: environment.pendingTrustPrompt?.id) { promptID in
                    guard let promptID else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        scrollProxy.scrollTo(promptID, anchor: .top)
                    }
                }
            }
            .frame(height: scrollHeight)
            .onPreferenceChange(VampSyncCompanionContentHeight.self) { height in
                contentHeight = height
            }

            VampSyncCompanionFooter(
                trustedCount: trustedPeers.count,
                isRuntimeActive: isRuntimeActive,
                supportsTerminalSessions: environment.runtimePolicy.supportsTerminalSessions,
                terminalModeEnabled: Binding(
                    get: { environment.terminalModeEnabled },
                    set: { environment.setTerminalModeEnabled($0) }
                ),
                updater: updater,
                appearance: $appearance,
                onRefresh: { Task { await refresh() } },
                onRestart: restart,
                onToggleRuntime: isRuntimeActive ? stop : start,
                onQuit: { NSApp.terminate(nil) }
            )
        }
        .frame(width: VampSyncCompanionDesign.width)
        .background(VampSyncCompanionBackground())
        .preferredColorScheme(appearance.colorScheme)
        .task { await refresh() }
        .task { await sampleStreamingRate() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await permissionsViewModel.refresh(requestOSPromptIfNeeded: false) }
        }
        .onChange(of: environment.pendingTrustPrompt?.id) { _ in
            Task { await refreshPeers() }
        }
        .confirmationDialog(
            pendingHostAction == .restart ? "Restart Vamp Sync?" : "Stop hosting?",
            isPresented: Binding(get: { pendingHostAction != nil }, set: { if !$0 { pendingHostAction = nil } }),
            titleVisibility: .visible
        ) {
            Button(pendingHostAction == .restart ? "Restart" : "Stop", role: .destructive) {
                switch pendingHostAction {
                case .restart: performRestart()
                case .stop: Task { await environment.stopRuntime() }
                case nil: break
                }
                pendingHostAction = nil
            }
            Button("Cancel", role: .cancel) { pendingHostAction = nil }
        } message: {
            Text("The connected device will be disconnected.")
        }
        .confirmationDialog(
            "Revoke \(peerToRevoke?.displayName ?? "this device")?",
            isPresented: Binding(get: { peerToRevoke != nil }, set: { if !$0 { peerToRevoke = nil } })
        ) {
            Button("Revoke", role: .destructive) {
                if let peer = peerToRevoke { revoke(peer) }
                peerToRevoke = nil
            }
            Button("Cancel", role: .cancel) { peerToRevoke = nil }
        } message: {
            Text("It is disconnected now and must be approved again before it can reconnect.")
        }
        .alert("Device update failed", isPresented: Binding(
            get: { deviceManagementError != nil },
            set: { if !$0 { deviceManagementError = nil } }
        )) {
            Button("OK", role: .cancel) { deviceManagementError = nil }
        } message: {
            Text(deviceManagementError ?? "Please try again.")
        }
    }

    private var state: VampSyncCompanionState {
        if sessionCoordinator.phase == .error {
            return .error(sessionCoordinator.errorMessage ?? "\(VampProductIdentity.syncName) could not start.")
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
            return .permissionMissing(blocker.title)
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

    private var activeFrameRate: Int? {
        guard sessionCoordinator.phase == .streaming || sessionCoordinator.activeApplicationName != nil else { return nil }
        return framesPerSecond
    }

    private func start() {
        Task { await environment.startRuntimeIfNeeded() }
    }

    private enum PendingHostAction: Identifiable {
        case stop, restart
        var id: Self { self }
    }

    /// Stopping or restarting while a client is connected ends its session; ask first.
    private func stop() {
        if sessionCoordinator.connectedClientName != nil {
            pendingHostAction = .stop
        } else {
            Task { await environment.stopRuntime() }
        }
    }

    private func restart() {
        if sessionCoordinator.connectedClientName != nil {
            pendingHostAction = .restart
        } else {
            performRestart()
        }
    }

    private func performRestart() {
        Task {
            await environment.stopRuntime()
            await environment.startRuntimeIfNeeded()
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
                deviceManagementError = "Could not revoke this device: \(error.localizedDescription)"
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
                deviceManagementError = "Could not reset this device for pairing: \(error.localizedDescription)"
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

private struct VampSyncCompanionBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        GeometryReader { proxy in
            Image("SyncBackdrop")
                .resizable()
                .scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .overlay {
                    if reduceTransparency {
                        Color(nsColor: .windowBackgroundColor)
                    } else {
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [.black.opacity(contrast == .increased ? 0.78 : 0.52),
                                   .black.opacity(contrast == .increased ? 0.88 : 0.68)]
                                : [.white.opacity(contrast == .increased ? 0.96 : 0.88),
                                   .white.opacity(contrast == .increased ? 0.98 : 0.94)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct VampSyncCompanionHeader: View {
    let state: VampSyncCompanionState
    let onClose: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            VampMiniHostMark(size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(VampProductIdentity.syncName)")
                    .font(vampSyncWordmarkFont(size: 18))
                    .kerning(0.4)
                    .foregroundStyle(palette.primary)
                    .accessibilityAddTraits(.isHeader)
                Text(Self.subtitle)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.tertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Spacer(minLength: 8)
            VampSyncStatusPill(text: statusLabel, color: statusColor)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(palette.primary.opacity(colorScheme == .dark ? 0.08 : 0.06)))
                    .overlay(Circle().strokeBorder(palette.border, lineWidth: 0.6))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(palette.secondary)
            .accessibilityLabel("Close \(VampProductIdentity.syncName)")
        }
        .padding(.horizontal, VampSyncCompanionDesign.inset)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }

    #if VAMP_APP_STORE
    private static let subtitle = "View Only · Mac App Store edition"
    #else
    private static let subtitle = "For Control and Stream"
    #endif

    private var statusLabel: String {
        switch state {
        case .stopped: "Offline"
        case .starting: "Starting"
        case .ready: "Ready"
        case .connected: "Connected"
        case .streaming: "Live"
        case .permissionMissing, .error: "Setup needed"
        }
    }

    private var statusColor: Color {
        switch state {
        case .ready, .connected, .streaming: palette.live
        case .permissionMissing, .error: palette.attention
        case .stopped, .starting: palette.idle
        }
    }
}

private struct VampSyncCompanionStatusCard: View {
    let state: VampSyncCompanionState
    let framesPerSecond: Int?
    let linkName: String
    /// The attached device sent its session token unencrypted (an app from before the signed key exchange).
    var usesLegacyToken = false
    let onStart: () -> Void
    let onStop: () -> Void
    let onRetry: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VampSyncCompanionSurface(raised: true) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    VampSyncIconTile(systemImage: icon, tint: tint, size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                            .tracking(-0.15)
                            .foregroundStyle(palette.primary)
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    action
                }

                if usesLegacyToken, isClientAttached {
                    Label("This device runs an older app that sends its session key unencrypted. Update Vamp Control or App Stream on it.",
                          systemImage: "exclamationmark.shield")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.primary)
                        .symbolRenderingMode(.multicolor)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.attention.opacity(0.12)))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.attention.opacity(0.4), lineWidth: 0.6))
                        .accessibilityIdentifier("sync.legacyClientNotice")
                }

                if isClientAttached {
                    Rectangle().fill(palette.border).frame(height: 0.6)
                    HStack {
                        VampSyncCompanionMetric(label: "FRAME", value: framesPerSecond.map { "\($0) fps" } ?? "—")
                        VampSyncCompanionMetric(label: "STREAM", value: streamKindLabel)
                        VampSyncCompanionMetric(label: "LINK", value: linkName)
                    }
                }
            }
        }
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }

    private var isClientAttached: Bool {
        switch state {
        case .connected, .streaming: true
        default: false
        }
    }

    private var streamKindLabel: String {
        if case .streaming = state { return "App window" }
        return "Desktop"
    }

    private var title: String {
        switch state {
        case .stopped: "\(VampProductIdentity.syncName) host is off"
        case .starting: "Starting secure host…"
        case .ready: "Ready to connect"
        case .connected(let client): "\(client) is connected"
        case .streaming(let application, _): "Streaming \(application)"
        case .permissionMissing(let permission): "\(permission) is required"
        case .error: "\(VampProductIdentity.syncName) needs attention"
        }
    }

    private var detail: String {
        switch state {
        case .stopped: "Pairing and private transport are offline."
        case .starting: "Preparing signed discovery and authenticated transport."
        case .ready: "Pair Control or Stream to share this Mac."
        case .connected(let client): "Sharing this Mac with \(client)."
        case .streaming(_, let client): "Only the selected app window is visible to \(client)."
        case .permissionMissing: "Grant access in System Settings, then re-check."
        case .error(let message): message
        }
    }

    private var icon: String {
        switch state {
        case .stopped: "power"
        case .starting: "arrow.triangle.2.circlepath"
        case .ready: "checkmark.seal.fill"
        case .connected: "iphone.and.arrow.forward"
        case .streaming: "macwindow.on.rectangle"
        case .permissionMissing: "lock.trianglebadge.exclamationmark"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch state {
        case .ready, .connected, .streaming: palette.live
        case .permissionMissing, .error: palette.attention
        case .stopped, .starting: palette.secondary
        }
    }

    @ViewBuilder private var action: some View {
        switch state {
        case .stopped:
            Button("Start", action: onStart).buttonStyle(VampSyncCapsuleButtonStyle(kind: .primary))
        case .error:
            Button("Retry", action: onRetry).buttonStyle(VampSyncCapsuleButtonStyle(kind: .primary))
        case .starting:
            ProgressView().controlSize(.small)
        default:
            Button("Stop", action: onStop).buttonStyle(VampSyncCapsuleButtonStyle(kind: .end))
        }
    }
}

private struct VampSyncCompanionMetric: View {
    let label: String
    let value: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VampSyncMetaLabel(label)
            Text(value)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }
}

private struct VampSyncCompanionApprovalCard: View {
    let prompt: HostAppEnvironment.TrustPrompt
    let onReject: () -> Void
    let onApprove: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VampSyncCompanionSurface(raised: true, tint: palette.attention) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    VampSyncIconTile(systemImage: "person.badge.key.fill", tint: palette.attention, size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Verify \(prompt.displayName)")
                            .font(.system(size: 14, weight: .semibold))
                            .tracking(-0.15)
                            .foregroundStyle(palette.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Wants to connect to this Mac. Nothing is shared until you approve.")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    VampSyncMetaLabel("Its fingerprint")
                    VampSyncFingerprintGrid(fingerprint: prompt.fingerprint, columns: 4, large: true)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Device fingerprint")
                        .accessibilityValue(prompt.fingerprint)
                }

                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.attention)
                        .accessibilityHidden(true)
                    Text("Compare this complete fingerprint with the one shown on the device through a separate trusted channel.")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(palette.primary.opacity(colorScheme == .dark ? 0.04 : 0.035)))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 0.6))

                HStack(spacing: 8) {
                    Spacer()
                    Button("Reject", role: .destructive, action: onReject)
                        .buttonStyle(VampSyncCapsuleButtonStyle(kind: .end))
                    Button(action: onApprove) {
                        Label("Codes match — approve", systemImage: "checkmark")
                    }
                    .buttonStyle(VampSyncCapsuleButtonStyle(kind: .primary))
                }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: VampSyncCompanionDesign.radius, style: .continuous)
                .strokeBorder(palette.attention.opacity(0.45), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }
}

private struct VampSyncCompanionPairingCard: View {
    @Binding var network: HostPairingAddress.Network
    let tailscaleAvailable: Bool
    let pairingLink: String?
    let pairingAddress: String?
    let fingerprint: String
    let copiedValue: String?
    let onCopy: (String) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VampSyncCompanionSurface(raised: true) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    if let pairingLink {
                        HostBrowserPairingQRCode(
                            pairingURL: pairingLink,
                            accessibilityLabel: "QR code for \(VampProductIdentity.streamName) pairing",
                            size: 116
                        )
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 10, y: 4)
                    } else {
                        Image(systemName: "qrcode").font(.system(size: 38, weight: .light))
                            .foregroundStyle(palette.secondary).frame(width: 116, height: 116)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(palette.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)))
                            .accessibilityLabel("No pairing code yet")
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Make the connection")
                                .font(.system(size: 14, weight: .semibold))
                                .tracking(-0.15)
                                .foregroundStyle(palette.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Scan with Stream, or discover this Mac in Control.")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        networkControl
                        HStack(spacing: 6) {
                            privatePill
                            if let pairingLink {
                                Button {
                                    onCopy(pairingLink)
                                } label: {
                                    Label(copiedValue == pairingLink ? "Copied" : "Copy link",
                                          systemImage: copiedValue == pairingLink ? "checkmark" : "link")
                                }
                                .buttonStyle(VampSyncCapsuleButtonStyle(kind: .quiet))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 8) {
                    Image(systemName: "network")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.tertiary)
                        .accessibilityHidden(true)
                    Text(pairingAddress ?? (network == .tailscale ? "Tailscale not connected" : "No network address"))
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(pairingAddress == nil ? palette.secondary : palette.primary)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                    if let pairingAddress {
                        Button {
                            onCopy(pairingAddress)
                        } label: {
                            Label(copiedValue == pairingAddress ? "Copied" : "Copy",
                                  systemImage: copiedValue == pairingAddress ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(VampSyncCapsuleButtonStyle(kind: .quiet))
                        .accessibilityLabel("Copy pairing address")
                    } else if network == .tailscale, !tailscaleAvailable {
                        Button("Open Tailscale") { _ = openTailscaleApplication() }
                            .buttonStyle(VampSyncCapsuleButtonStyle(kind: .secondary))
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.primary.opacity(colorScheme == .dark ? 0.04 : 0.035)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 0.6))

                Rectangle().fill(palette.border).frame(height: 0.6)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VampSyncMetaLabel("This Mac’s fingerprint")
                        Spacer()
                        Button {
                            onCopy(fingerprint)
                        } label: {
                            Label(copiedValue == fingerprint ? "Copied" : "Copy",
                                  systemImage: copiedValue == fingerprint ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(VampSyncCapsuleButtonStyle(kind: .quiet))
                        .accessibilityLabel("Copy host fingerprint")
                    }
                    VampSyncFingerprintGrid(fingerprint: fingerprint, columns: 8, large: false)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Host fingerprint")
                        .accessibilityValue(fingerprint)
                    Text("Every new device needs your approval.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.secondary)
                }
            }
        }
    }

    /// Wi-Fi or Tailscale, offered only when Tailscale is up (or already chosen).
    @ViewBuilder private var networkControl: some View {
        if tailscaleAvailable || network == .tailscale {
            HStack(spacing: 2) {
                segment("Wi-Fi", .localWiFi)
                segment("Tailscale", .tailscale)
            }
            .padding(3)
            .background(Capsule().fill(Color.black.opacity(colorScheme == .dark ? 0.28 : 0.05)))
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.6))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Pair over")
            .accessibilityIdentifier("sync-pairing-network")
            .help("Pair over Local Wi-Fi or Tailscale")
        }
    }

    private func segment(_ title: String, _ value: HostPairingAddress.Network) -> some View {
        let selected = network == value
        return Button { network = value } label: {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.primary : palette.secondary)
                .frame(maxWidth: .infinity, minHeight: 22)
                .background {
                    if selected {
                        Capsule().fill(palette.primary.opacity(colorScheme == .dark ? 0.14 : 0.10))
                            .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var privatePill: some View {
        HStack(spacing: 5) {
            Image(systemName: network == .tailscale ? "point.3.connected.trianglepath.dotted" : "lock.fill")
                .font(.system(size: 9, weight: .semibold))
                .accessibilityHidden(true)
            Text(network == .tailscale ? "Tailscale" : "Private")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .tracking(0.8)
                .textCase(.uppercase)
        }
        .foregroundStyle(palette.secondary)
        .padding(.horizontal, 9)
        .frame(height: 22)
        .background(Capsule().fill(palette.primary.opacity(colorScheme == .dark ? 0.06 : 0.05)))
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.6))
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }
}

/// Store edition only: promotes the free website edition, which adds remote
/// control. It opens the browser; it never downloads or installs.
private struct VampSyncWebsiteEditionCard: View {
    private static let extras: [(title: LocalizedStringKey, icon: String)] = [
        ("Keyboard & mouse", "keyboard"),
        ("Window control", "macwindow"),
        ("Remote Unlock", "lock.open"),
    ]
    @Environment(\.colorScheme) private var colorScheme
    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }
    /// Set once the person hides the card; Compare Editions… in the options menu still opens the page.
    @AppStorage("sync.promo.websiteEditionHidden") private var hidden = false
    @State private var confirming = false

    /// The shared Vamp promo card (Control and Sync use the same one): clear
    /// glass over a crimson bloom, a light capsule CTA, never a crimson button.
    var body: some View {
        if !hidden { card }
    }

    private var card: some View {
        VampSyncCompanionSurface(raised: true) {
            if confirming { approval } else { promo }
        }
        .animation(.snappy, value: confirming)
        .background {
            // Behind the glass, so the card reads as crimson without putting text on colour.
            RoundedRectangle(cornerRadius: VampSyncCompanionDesign.radius, style: .continuous)
                .fill(RadialGradient(
                    colors: [palette.crimson.opacity(colorScheme == .dark ? 0.40 : 0.20), palette.crimson.opacity(0)],
                    center: .topLeading,
                    startRadius: 0,
                    endRadius: 300
                ))
                .allowsHitTesting(false)
        }
    }

    private var promo: some View {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 14) {
                    VampMiniHostMark(size: 48)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "cursorarrow")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(palette.crimson, in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.5))
                                .offset(x: 6, y: 6)
                                .accessibilityHidden(true)
                        }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("WEBSITE EDITION · FREE")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .tracking(1.1)
                            .foregroundStyle(palette.crimsonInk)
                        Text("Control your Mac, not just view it")
                            .font(.system(size: 15, weight: .semibold))
                            .tracking(-0.15)
                            .foregroundStyle(palette.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("This App Store edition is View Only. The free website edition adds full remote control after you approve Accessibility.")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    dismissButton
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) { chips }
                    // Two rows before three: the popover is narrow, the chips are not.
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) { ForEach(Self.extras.prefix(2), id: \.icon) { chip($0) } }
                        HStack(spacing: 5) { ForEach(Self.extras.dropFirst(2), id: \.icon) { chip($0) } }
                    }
                    VStack(alignment: .leading, spacing: 5) { chips }
                }

                HStack(spacing: 14) {
                    Link(destination: VampProductLinks.syncEditions) {
                        Label("Get it on thevamp.app", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(VampSyncCapsuleButtonStyle(kind: .light))
                    .help("https://thevamp.app/sync/#editions")
                    .accessibilityHint("Opens the Vamp Sync website in your browser")
                    Spacer(minLength: 0)
                    Link("Privacy", destination: VampProductLinks.privacy)
                        .foregroundStyle(palette.secondary)
                    Link("Support", destination: VampProductLinks.support)
                        .foregroundStyle(palette.secondary)
                }
                .font(.system(size: 12))
            }
    }

    private var dismissButton: some View {
        Button { confirming = true } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(palette.secondary)
                .frame(width: 26, height: 26)
                .background(palette.primary.opacity(0.08), in: Circle())
                .overlay(Circle().strokeBorder(palette.border, lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Dismiss")
        .accessibilityLabel("Dismiss")
        .accessibilityHint("Asks before hiding the website edition card")
    }

    /// Hiding asks first, and says where the page still is.
    private var approval: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "eye")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(palette.primary)
                    .frame(width: 48, height: 48)
                    .background(palette.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.border, lineWidth: 0.5))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("WEBSITE EDITION")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(1.1)
                        .foregroundStyle(palette.crimsonInk)
                    Text("Hide this card?")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.primary)
                    Text("This edition stays View Only. Compare Editions… in the options menu still opens the website edition page.")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                Button("Hide Card") { withAnimation(.snappy) { hidden = true } }
                    .buttonStyle(VampSyncCapsuleButtonStyle(kind: .light))
                Button("Keep It") { confirming = false }
                    .buttonStyle(VampSyncCapsuleButtonStyle(kind: .secondary))
                Spacer(minLength: 0)
            }
        }
    }

    private var chips: some View {
        ForEach(Self.extras, id: \.icon) { chip($0) }
    }

    private func chip(_ extra: (title: LocalizedStringKey, icon: String)) -> some View {
            HStack(spacing: 5) {
                Image(systemName: extra.icon)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.crimsonInk)
                    .accessibilityHidden(true)
                Text(extra.title)
                    .foregroundStyle(palette.primary)
            }
            .font(.system(size: 10.5, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(palette.crimson.opacity(colorScheme == .dark ? 0.14 : 0.08), in: Capsule())
            .overlay(Capsule().strokeBorder(palette.crimson.opacity(0.5), lineWidth: 0.6))
    }
}

private struct VampSyncCompanionAccessCard: View {
    let supportsRemoteUnlock: Bool
    let supportsTerminalSessions: Bool
    @Binding var terminalModeEnabled: Bool
    let statuses: [FriendlyPermissionStatus]
    @Binding var remoteUnlockEnabled: Bool
    let isRefreshing: Bool
    let onRefresh: () -> Void
    let onOpenSettings: (PermissionKind) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VampSyncCompanionSurface {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Mac access")
                        .font(.system(size: 14, weight: .semibold))
                        .tracking(-0.15)
                        .foregroundStyle(palette.primary)
                    Spacer()
                    Button(action: onRefresh) {
                        Image(systemName: isRefreshing ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(palette.primary.opacity(colorScheme == .dark ? 0.08 : 0.06)))
                            .overlay(Circle().strokeBorder(palette.border, lineWidth: 0.6))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.secondary)
                    .accessibilityLabel("Refresh permission status")
                }

                VStack(spacing: 0) {
                    ForEach(Array(statuses.enumerated()), id: \.element.kind) { index, status in
                        if index > 0 { VampSyncRowDivider() }
                        VampSyncCompanionPermissionRow(
                            kind: status.kind,
                            title: status.title,
                            state: status.authorizationState,
                            onSettings: { onOpenSettings(status.kind) }
                        )
                        .help(status.kind == .screenRecording
                              ? "Shares your desktop or selected app window."
                              : "Allows touch and keyboard control from your paired device.")
                    }

                    if supportsTerminalSessions {
                        if !statuses.isEmpty { VampSyncRowDivider() }
                        HStack(alignment: .center, spacing: 11) {
                            VampSyncIconTile(systemImage: "terminal")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Terminal Mode")
                                    .font(.system(size: 13))
                                    .foregroundStyle(palette.primary)
                                Text("Allow remote shells, agent prompts, and browser terminal control.")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(palette.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 6)
                            Toggle("Terminal Mode", isOn: $terminalModeEnabled)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 12)
                    }

                    if supportsRemoteUnlock {
                        if !statuses.isEmpty { VampSyncRowDivider() }
                        HStack(alignment: .center, spacing: 11) {
                            VampSyncIconTile(systemImage: "lock.open")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Remote Unlock")
                                    .font(.system(size: 13))
                                    .foregroundStyle(palette.primary)
                                Text("Let a paired device unlock this Mac with your login password. Passwords are never stored.")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(palette.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 6)
                            Toggle("Remote Unlock", isOn: $remoteUnlockEnabled)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }
                        .padding(.vertical, 9)
                        .padding(.horizontal, 12)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(palette.primary.opacity(colorScheme == .dark ? 0.035 : 0.03)))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 0.6))
            }
        }
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }
}

/// Hairline between rows inside a grouped list.
private struct VampSyncRowDivider: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Rectangle().fill(VampSyncCompanionPalette(colorScheme: colorScheme).border).frame(height: 0.6)
    }
}

private struct VampSyncCompanionPermissionRow: View {
    let kind: PermissionKind
    let title: String
    let state: PermissionAuthorizationState
    let onSettings: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 11) {
            VampSyncIconTile(systemImage: kind == .screenRecording ? "rectangle.dashed.badge.record" : "cursorarrow.rays")
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(palette.primary)
            Spacer()
            if state == .granted {
                VampSyncStatusPill(text: "Allowed", color: palette.live)
            } else {
                Button("Open Settings", action: onSettings)
                    .buttonStyle(VampSyncCapsuleButtonStyle(kind: .secondary))
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }
}

private struct VampSyncCompanionDevicesCard: View {
    let trustedPeers: [TrustedPeer]
    let revokedPeers: [TrustedPeer]
    let isRefreshing: Bool
    let onRevoke: (TrustedPeer) -> Void
    let onPairAgain: (TrustedPeer) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VampSyncCompanionSurface {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Trusted devices")
                        .font(.system(size: 14, weight: .semibold))
                        .tracking(-0.15)
                        .foregroundStyle(palette.primary)
                    Spacer()
                    if isRefreshing { ProgressView().controlSize(.small) }
                    VampSyncMetaLabel("\(trustedPeers.count)")
                        .monospacedDigit()
                }
                if trustedPeers.isEmpty && revokedPeers.isEmpty {
                    Text("Your devices will appear here after pairing.")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.secondary)
                } else {
                    VStack(spacing: 0) {
                        if trustedPeers.isEmpty {
                            Text("Your devices will appear here after pairing.")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.secondary)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .padding(.horizontal, 12)
                        }
                        ForEach(Array(trustedPeers.enumerated()), id: \.element.id) { index, peer in
                            if index > 0 { VampSyncRowDivider() }
                            VampSyncCompanionDeviceRow(
                                peer: peer,
                                actionTitle: "Revoke",
                                isDestructive: true,
                                action: { onRevoke(peer) }
                            )
                        }
                        if !revokedPeers.isEmpty {
                            VampSyncRowDivider()
                            HStack {
                                VampSyncMetaLabel("Revoked")
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 9)
                            .padding(.bottom, 2)
                            ForEach(revokedPeers) { peer in
                                VampSyncCompanionDeviceRow(
                                    peer: peer,
                                    actionTitle: "Pair again",
                                    isDestructive: false,
                                    action: { onPairAgain(peer) }
                                )
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(palette.primary.opacity(colorScheme == .dark ? 0.035 : 0.03)))
                    .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 0.6))
                }
            }
        }
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }
}

private struct VampSyncCompanionDeviceRow: View {
    let peer: TrustedPeer
    let actionTitle: String
    let isDestructive: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            VampSyncIconTile(systemImage: icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.primary)
                    .lineLimit(1)
                Text(peer.fingerprint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button(actionTitle, role: isDestructive ? .destructive : nil, action: action)
                .buttonStyle(VampSyncCapsuleButtonStyle(kind: isDestructive ? .end : .secondary))
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .frame(minHeight: 46)
        .opacity(isDestructive ? 1 : 0.75)
    }

    /// The peer record has no device type; the name the device chose is the best hint.
    private var icon: String {
        let name = peer.displayName.lowercased()
        if !isDestructive { return "iphone.slash" }
        if name.contains("ipad") { return "ipad" }
        if name.contains("mac") { return "laptopcomputer" }
        return "iphone"
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }
}

private struct VampSyncCompanionFooter: View {
    let trustedCount: Int
    let isRuntimeActive: Bool
    let supportsTerminalSessions: Bool
    @Binding var terminalModeEnabled: Bool
    @ObservedObject var updater: VampSyncUpdater
    @Binding var appearance: VampSyncAppearance
    let onRefresh: () -> Void
    let onRestart: () -> Void
    let onToggleRuntime: () -> Void
    let onQuit: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(HostSessionTokenPolicy.legacyClientsDefaultsKey) private var allowLegacyClients = true

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 10.5, weight: .semibold))
                    .accessibilityHidden(true)
                Text("Private connection · no relay")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .tracking(0.8)
                    .textCase(.uppercase)
            }
            .foregroundStyle(palette.tertiary)
            .help(buildLabel)
            Spacer()
            Button(isRuntimeActive ? "Stop host" : "Start host", action: onToggleRuntime)
                .buttonStyle(VampSyncCapsuleButtonStyle(kind: .quiet))
            Menu {
                Button("Refresh status", action: onRefresh)
                Button("Restart host", action: onRestart)
                Divider()
                if supportsTerminalSessions {
                    Toggle("Terminal Mode", isOn: $terminalModeEnabled)
                }
                Toggle("Allow Older Vamp Apps (unsealed token)", isOn: $allowLegacyClients)
                Divider()
                Button(VampSyncUpdater.usesStoreUpdates ? "App Store Updates…" : "Check for Updates…", action: updater.checkForUpdates)
                    .disabled(!updater.canCheckForUpdates)
                if !VampSyncUpdater.usesStoreUpdates {
                    Toggle("Check for updates automatically", isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: updater.setAutomaticallyChecksForUpdates
                    ))
                }
                Divider()
                ForEach(VampSyncAppearance.allCases) { option in
                    Button { appearance = option } label: {
                        Label(option.title, systemImage: option.systemImage)
                    }
                }
                Divider()
                Link("Compare Editions…", destination: VampProductLinks.syncEditions)
                Link("Privacy Policy…", destination: VampProductLinks.privacy)
                Link("Support…", destination: VampProductLinks.support)
                Divider()
                Button("Quit \(VampProductIdentity.syncName)", action: onQuit)
            } label: {
                Image(systemName: "ellipsis").frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("\(VampProductIdentity.syncName) settings")
        }
        .padding(.horizontal, VampSyncCompanionDesign.inset)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) { Rectangle().fill(palette.border).frame(height: 0.5) }
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }

    private var buildLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "v\(version) · build \(build) · \(trustedCount) trusted"
    }
}

private struct VampSyncCompanionSurface<Content: View>: View {
    let raised: Bool
    let tint: Color?
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(
        raised: Bool = false,
        tint: Color? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.raised = raised
        self.tint = tint
        self.content = content()
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VampSyncCompanionDesign.radius, style: .continuous)
    }

    var body: some View {
        content
            .padding(16)
            .background {
                GeometryReader { proxy in
                    surface
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.06), radius: 14, y: 6)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                // Hairline rim, brighter along the top edge like the rest of the Vamp glass.
                shape.strokeBorder(tint?.opacity(0.32) ?? palette.border, lineWidth: 0.65)
                    .allowsHitTesting(false)
            }
            .overlay {
                shape.strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.10 : 0.5), lineWidth: 0.65)
                    .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
                    .allowsHitTesting(false)
            }
    }

    @ViewBuilder private var surface: some View {
        if reduceTransparency {
            shape.fill(Color(nsColor: raised ? .controlBackgroundColor : .windowBackgroundColor))
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular.tint(tint?.opacity(0.08)), in: shape)
            } else {
                shape.fill(.thinMaterial)
            }
            #else
            shape.fill(.thinMaterial)
            #endif
        }
    }

    private var palette: VampSyncCompanionPalette { .init(colorScheme: colorScheme) }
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
