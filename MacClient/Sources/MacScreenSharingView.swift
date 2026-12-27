import AppKit
import ScreenSharingRFB
import SharedModels
import SharedUtilities
import SwiftUI
import UniformTypeIdentifiers

/// Holds an active macOS Screen Sharing (RFB / VNC) session for `MacShellView`.
@MainActor
final class MacScreenSharingSessionModel: ObservableObject {
    @Published private(set) var activeHost: SavedScreenSharingHost?
    @Published private(set) var tunnelStatus: String?
    @Published private(set) var tunnelError: String?
    @Published var clipboardToast: String?
    let rfbSession = RFBClientSession()
    let library = ScreenSharingLibraryViewModel()

    private var tunnelForwarder: SSHTunnelForwarder?
    private var lastPassword: String = ""
    /// True once this connection has shown the remote Mac, so an error can say it dropped.
    private(set) var didMarkConnected = false

    var isConnectedOrConnecting: Bool {
        activeHost != nil
    }

    var currentPassword: String {
        lastPassword
    }

    func connect(host: SavedScreenSharingHost, password: String) {
        disconnect()
        let saved = library.saveHost(host, password: password)
        activeHost = saved
        lastPassword = password
        didMarkConnected = false
        tunnelError = nil
        tunnelStatus = nil

        let target = library.resolvedConnectTarget(for: saved)
        let credentials = RFBCredentials(authMode: saved.authMode, username: saved.username, password: password)
        let effectiveViewOnly = saved.viewOnly || !MacDistributionPolicy.allowsRemoteChanges

        rfbSession.onRemoteClipboard = { [weak self] text in
            guard MacDistributionPolicy.allowsRemoteChanges else { return }
            let enabled = UserDefaults.standard.object(forKey: "client.clipboard.enabled") as? Bool ?? true
            guard enabled else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self?.showClipboardToast("Copied from remote Mac")
        }

        if let tunnel = saved.sshTunnel, tunnel.enabled {
            tunnelStatus = "Opening SSH tunnel to \(tunnel.sshHost)…"
            let sshPassword = SSHTunnelKeyStore.loadSSHPassword(for: saved.id)
            let forwarder = SSHTunnelForwarder(config: tunnel, sshPassword: sshPassword)
            self.tunnelForwarder = forwarder
            Task { [weak self] in
                guard let self else { return }
                do {
                    let localPort = try await forwarder.start()
                    // Cancelled, or replaced by another Mac, while the tunnel was opening.
                    guard self.tunnelForwarder === forwarder else { return forwarder.stop() }
                    self.tunnelStatus = nil
                    self.rfbSession.connect(
                        host: "127.0.0.1",
                        port: localPort,
                        credentials: credentials,
                        viewOnly: effectiveViewOnly
                    )
                } catch {
                    guard self.tunnelForwarder === forwarder else { return forwarder.stop() }
                    self.tunnelStatus = nil
                    self.tunnelError = error.localizedDescription
                    forwarder.stop()
                    self.tunnelForwarder = nil
                }
            }
        } else {
            rfbSession.connect(
                host: target.hostname,
                port: target.port,
                credentials: credentials,
                viewOnly: effectiveViewOnly
            )
        }
    }

    func retry() {
        guard let host = activeHost else { return }
        connect(host: host, password: lastPassword)
    }

    func markConnectedIfNeeded() {
        guard !didMarkConnected, let id = activeHost?.id else { return }
        didMarkConnected = true
        library.markConnected(id)
    }

    func showClipboardToast(_ message: String) {
        clipboardToast = message
        MacBrand.announce(message)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            if self?.clipboardToast == message {
                self?.clipboardToast = nil
            }
        }
    }

    func disconnect() {
        rfbSession.disconnect()
        tunnelForwarder?.stop()
        tunnelForwarder = nil
        tunnelStatus = nil
        tunnelError = nil
        clipboardToast = nil
        lastPassword = ""
        didMarkConnected = false
        activeHost = nil
    }
}

/// Native macOS interactive RFB / Screen Sharing canvas forwarding pointer, scroll, and keyboard events.
struct MacRFBCanvasView: NSViewRepresentable {
    @ObservedObject var session: RFBClientSession
    var displayMode: DisplayMappingEngine.DisplayMode = .fitDisplay

    func makeNSView(context: Context) -> InteractiveRFBNSView {
        let view = InteractiveRFBNSView()
        view.session = session
        view.displayMode = displayMode
        return view
    }

    func updateNSView(_ nsView: InteractiveRFBNSView, context: Context) {
        nsView.session = session
        nsView.displayMode = displayMode
        nsView.updateFrame(session.latestFrame)
    }

    final class InteractiveRFBNSView: NSView {
        weak var session: RFBClientSession?
        var displayMode: DisplayMappingEngine.DisplayMode = .fitDisplay {
            didSet {
                guard oldValue != displayMode else { return }
                updateContentsGravity()
                needsLayout = true
            }
        }
        private var trackingArea: NSTrackingArea?
        private var contentLayer = CALayer()

        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.masksToBounds = true
            contentLayer.contentsGravity = .resizeAspect
            contentLayer.backgroundColor = NSColor.black.cgColor
            layer?.addSublayer(contentLayer)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        private func updateContentsGravity() {
            switch displayMode {
            case .fillScreen:
                contentLayer.contentsGravity = .resizeAspectFill
            case .fitDisplay, .actualSize:
                contentLayer.contentsGravity = .resizeAspect
            }
        }

        private func contentRect() -> CGRect? {
            guard let session else { return nil }
            let visible = session.visibleDesktopRect.size
            guard visible.width > 0, visible.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
            let pixelScale = Double(window?.backingScaleFactor ?? 2)
            return MacRemoteContentLayout.rect(
                imageSize: visible,
                viewSize: bounds.size,
                pixelScale: pixelScale,
                mode: displayMode
            )
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            if displayMode == .actualSize, let rect = contentRect() {
                contentLayer.frame = rect
            } else {
                contentLayer.frame = bounds
            }
        }

        func updateFrame(_ image: CGImage?) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer.contents = image
            if displayMode == .actualSize, let rect = contentRect() {
                contentLayer.frame = rect
            } else {
                contentLayer.frame = bounds
            }
            CATransaction.commit()
        }

        /// Keys, modifiers, and mouse buttons the remote Mac currently has down. AppKit sends no
        /// key-up for ⌘ shortcuts, nor for anything released in another app, so releases are tracked here.
        private var heldKeys: [UInt16: UInt32] = [:]
        private var heldModifiers: [UInt32] = []
        private var heldButtonMask: UInt8 = 0
        private var controlClickIsDown = false
        private var lastNormalizedPoint: (Double, Double) = (0.5, 0.5)
        private var resignKeyObserver: NSObjectProtocol?
        private var beginSheetObserver: NSObjectProtocol?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            releaseAllHeldInput()
            if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
            if let beginSheetObserver { NotificationCenter.default.removeObserver(beginSheetObserver) }
            resignKeyObserver = newWindow.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.releaseAllHeldInput() }
                }
            }
            beginSheetObserver = newWindow.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.releaseAllHeldInput() }
                }
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func resignFirstResponder() -> Bool {
            releaseAllHeldInput()
            return super.resignFirstResponder()
        }

        private func releaseAllHeldInput() {
            releaseHeldButtons()
            releaseHeldKeys()
        }

        private func releaseHeldButtons() {
            controlClickIsDown = false
            guard heldButtonMask != 0 else { return }
            heldButtonMask = 0
            session?.sendPointerNormalized(x: lastNormalizedPoint.0, y: lastNormalizedPoint.1, buttonMask: 0)
        }

        private func releaseHeldKeys() {
            for sym in heldKeys.values { session?.sendKeySym(sym, down: false) }
            heldKeys.removeAll()
            syncModifiers([])
        }

        private var canControl: Bool {
            MacDistributionPolicy.allowsRemoteChanges && session?.isViewOnly == false
        }

        /// Holds the same modifiers on the remote Mac as here, so ⌘-click and ⇧-drag work too.
        private func syncModifiers(_ flags: NSEvent.ModifierFlags) {
            let wanted = canControl ? RFBKeySymMapper.modifierKeySyms(for: keyboardModifiers(from: flags)) : []
            for sym in heldModifiers where !wanted.contains(sym) { session?.sendKeySym(sym, down: false) }
            for sym in wanted where !heldModifiers.contains(sym) { session?.sendKeySym(sym, down: true) }
            heldModifiers = wanted
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        private func normalizedPoint(for event: NSEvent, clampToBounds: Bool = false) -> (Double, Double)? {
            guard let rect = contentRect(), rect.width > 0, rect.height > 0 else { return nil }
            let pt = convert(event.locationInWindow, from: nil)
            let nx = (pt.x - rect.minX) / rect.width
            let ny = (pt.y - rect.minY) / rect.height
            if !clampToBounds {
                guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
                let clamped = (Double(nx), Double(ny))
                lastNormalizedPoint = clamped
                return clamped
            }
            let clamped = (min(max(Double(nx), 0), 1), min(max(Double(ny), 0), 1))
            lastNormalizedPoint = clamped
            return clamped
        }

        override func mouseMoved(with event: NSEvent) {
            guard canControl, let (x, y) = normalizedPoint(for: event) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            guard canControl, let (x, y) = normalizedPoint(for: event) else { return }
            let translated = RemotePrimaryClickTranslation.button(
                controlPressed: event.modifierFlags.contains(.control)
            )
            let bit: UInt8 = translated == .right ? RFBMouseButtonMask.right : RFBMouseButtonMask.left
            if translated == .right { controlClickIsDown = true }
            heldButtonMask |= bit
            syncModifiers(event.modifierFlags)
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func mouseDragged(with event: NSEvent) {
            guard canControl, let (x, y) = normalizedPoint(for: event, clampToBounds: true) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func mouseUp(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event, clampToBounds: true) else { return }
            let bit: UInt8
            if controlClickIsDown {
                controlClickIsDown = false
                bit = RFBMouseButtonMask.right
            } else {
                bit = RFBMouseButtonMask.left
            }
            let wasDown = (heldButtonMask & bit) != 0
            heldButtonMask &= ~bit
            guard canControl || wasDown else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func rightMouseDragged(with event: NSEvent) {
            guard canControl, let (x, y) = normalizedPoint(for: event, clampToBounds: true) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func otherMouseDragged(with event: NSEvent) {
            guard canControl, let (x, y) = normalizedPoint(for: event, clampToBounds: true) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func rightMouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            guard canControl, let (x, y) = normalizedPoint(for: event) else { return }
            heldButtonMask |= RFBMouseButtonMask.right
            syncModifiers(event.modifierFlags)
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func rightMouseUp(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event, clampToBounds: true) else { return }
            let wasDown = (heldButtonMask & RFBMouseButtonMask.right) != 0
            heldButtonMask &= ~RFBMouseButtonMask.right
            guard canControl || wasDown else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func otherMouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            guard canControl, let (x, y) = normalizedPoint(for: event) else { return }
            heldButtonMask |= RFBMouseButtonMask.middle
            syncModifiers(event.modifierFlags)
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func otherMouseUp(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event, clampToBounds: true) else { return }
            let wasDown = (heldButtonMask & RFBMouseButtonMask.middle) != 0
            heldButtonMask &= ~RFBMouseButtonMask.middle
            guard canControl || wasDown else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: heldButtonMask)
        }

        override func scrollWheel(with event: NSEvent) {
            guard canControl else { return }
            session?.sendScroll(deltaX: Double(event.scrollingDeltaX) * 0.2, deltaY: Double(event.scrollingDeltaY) * 0.2)
        }

        override func keyDown(with event: NSEvent) {
            guard canControl else { return }
            syncModifiers(event.modifierFlags)
            guard let sym = heldKeys[event.keyCode]
                ?? RFBKeySymMapper.keySym(forMacKeyCode: event.keyCode, shifted: event.modifierFlags.contains(.shift)) else { return }
            heldKeys[event.keyCode] = sym
            session?.sendKeySym(sym, down: true)
        }

        override func keyUp(with event: NSEvent) {
            guard let sym = heldKeys.removeValue(forKey: event.keyCode) else { return }
            session?.sendKeySym(sym, down: false)
        }

        override func flagsChanged(with event: NSEvent) {
            guard canControl || !heldModifiers.isEmpty else { return }
            syncModifiers(event.modifierFlags)
        }

        /// ⌘ shortcuts go to the remote Mac, except the ones this app shows in its own menus.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.type == .keyDown, event.modifierFlags.contains(.command),
                  canControl,
                  window?.isKeyWindow == true,
                  window?.firstResponder === self,
                  window?.attachedSheet == nil,
                  !RemoteKeyEquivalentPolicy.staysLocal(
                      characters: event.charactersIgnoringModifiers ?? "",
                      modifiers: event.modifierFlags,
                      keepsDisplayShortcutsLocal: false
                  ) else { return false }
            keyDown(with: event)
            keyUp(with: event)
            return true
        }

        private func keyboardModifiers(from flags: NSEvent.ModifierFlags) -> KeyboardModifierFlags {
            var mods: KeyboardModifierFlags = []
            if flags.contains(.shift) { mods.insert(.shift) }
            if flags.contains(.control) { mods.insert(.control) }
            if flags.contains(.option) { mods.insert(.option) }
            if flags.contains(.command) { mods.insert(.command) }
            return mods
        }
    }
}

/// Full-window macOS Screen Sharing session view.
struct MacScreenSharingRemoteView: View {
    @ObservedObject var model: MacScreenSharingSessionModel
    @ObservedObject private var session: RFBClientSession
    @State private var showsEditSheet = false
    @State private var showsScreenAI = false
    @State private var showsConnectionDetails = false
    @State private var showsStats = true
    @State private var confirmBiometricUnlock = false
    @State private var preferences = MacConnectionPreferences()
    @State private var loadedPreferenceKey: String?
    /// Keeps this Mac's display awake while the remote one is on screen.
    @State private var activity: NSObjectProtocol?

    init(model: MacScreenSharingSessionModel) {
        self.model = model
        self.session = model.rfbSession
    }

    private var preferenceKey: String? {
        model.activeHost.map { "rfb:\($0.id.uuidString)" }
    }

    private var displayMode: DisplayMappingEngine.DisplayMode {
        DisplayMappingEngine.DisplayMode(rawValue: preferences.displayModeRaw) ?? .fitDisplay
    }

    private var effectiveViewOnly: Bool {
        !MacDistributionPolicy.allowsRemoteChanges || session.isViewOnly
    }

    private func loadPreferences() {
        guard let key = preferenceKey, key != loadedPreferenceKey else { return }
        preferences = MacConnectionPreferenceStore().load(for: key)
        loadedPreferenceKey = key
    }

    private var transportRegistrationID: String {
        "rfb-mac-\(ObjectIdentifier(model).hashValue)"
    }

    private func registerActiveTransport() {
        let id = transportRegistrationID
        let modelRef = model
        let rfbSession = session
        ActiveTransportRegistry.shared.register(
            id: id,
            kind: .screenSharingRFB,
            snapshotProvider: { [weak modelRef, weak rfbSession] in
                guard let rfbSession else { return nil }
                let isConnected: Bool
                switch rfbSession.state {
                case .connected: isConnected = true
                case .disconnected: return nil
                default: isConnected = false
                }
                return ActiveRemoteSessionSummary(
                    id: id,
                    transport: .screenSharingRFB,
                    hostName: modelRef?.activeHost?.displayName ?? (rfbSession.desktopName.isEmpty ? nil : rfbSession.desktopName),
                    isStreamingVideo: rfbSession.latestFrame != nil,
                    isConnectingOrReconnecting: !isConnected,
                    isViewOnly: rfbSession.isViewOnly,
                    startedAt: nil
                )
            },
            disconnectHandler: { [weak modelRef] _ in
                modelRef?.disconnect()
            }
        )
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if case .connected = session.state {
                MacRFBCanvasView(session: session, displayMode: displayMode)
            } else {
                statusOverlay
            }
        }
        .focusedSceneValue(\.remoteDisplayMode, $preferences.displayModeRaw)
        .focusedSceneValue(\.sessionActions, MacSessionFocusedActions(
            canScreenshot: session.latestFrame != nil,
            captureScreenshot: captureScreenshot
        ))
        .onAppear {
            loadPreferences()
            if !MacDistributionPolicy.allowsRemoteChanges && !session.isViewOnly {
                session.isViewOnly = true
            }
            registerActiveTransport()
        }
        .onDisappear {
            ActiveTransportRegistry.shared.unregister(id: transportRegistrationID)
        }
        .onChange(of: preferenceKey) { _ in loadPreferences() }
        .onChange(of: preferences) { value in
            guard let key = loadedPreferenceKey, key == preferenceKey else { return }
            MacConnectionPreferenceStore().save(value, for: key)
        }
        .overlay(alignment: .bottomLeading) {
            if showsStats, case .connected = session.state {
                rfbLiveStats
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if let toast = model.clipboardToast {
                Text(toast)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.78), in: Capsule())
                    .padding(.top, 12)
                    .transition(.opacity)
            }
        }
        .animation(MacBrand.motion(.easeOut(duration: 0.18)), value: model.clipboardToast)
        .onChange(of: session.state) { newState in
            if case .connected = newState {
                model.markConnectedIfNeeded()
                if activity == nil {
                    activity = ProcessInfo.processInfo.beginActivity(
                        options: [.idleDisplaySleepDisabled, .userInitiatedAllowingIdleSystemSleep],
                        reason: "Active Screen Sharing session"
                    )
                }
            } else {
                endActivity()
            }
        }
        .onDisappear(perform: endActivity)
        .alert("Unlock remote Mac?", isPresented: $confirmBiometricUnlock) {
            Button("Authenticate & Type Password", role: .destructive) {
                performBiometricUnlock()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will type your saved Mac login password into whichever text field is currently focused on \(model.activeHost?.displayName ?? "the remote Mac") and press Return. Continue only if you see the login or lock screen.")
        }
        .sheet(isPresented: $showsEditSheet) {
            MacScreenSharingConnectSheet(
                model: model,
                editingHost: model.activeHost,
                initialPassword: model.currentPassword,
                allowsNewSession: { true },
                onSessionBlocked: {}
            )
        }
        .sheet(isPresented: $showsScreenAI) {
            MacScreenAIView(
                frameSource: { session.latestFrame.map { ScreenAIFrameSource.image($0) } },
                canRunPlan: { !effectiveViewOnly },
                readinessMessage: {
                    if !MacDistributionPolicy.allowsRemoteChanges { return "App Store edition is View Only." }
                    if session.isViewOnly { return "Turn off View Only to run automated steps." }
                    return nil
                },
                onSendText: { text in
                    guard !effectiveViewOnly else { return }
                    session.sendText(text)
                },
                onSendKey: { keyCode in
                    guard !effectiveViewOnly else { return }
                    session.sendMacKeyTap(keyCode: keyCode)
                }
            )
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    model.disconnect()
                } label: {
                    Label("Disconnect", systemImage: "chevron.left")
                }
                .help("Disconnect from Screen Sharing")
            }
            ToolbarItem(placement: .principal) {
                Button { showsConnectionDetails.toggle() } label: {
                    HStack(spacing: 8) {
                        Text(model.activeHost?.displayName ?? "Screen Sharing")
                            .font(.headline)
                        if session.stats.width > 0 {
                            let visibleSize = session.visibleDesktopRect.size
                            let w = visibleSize.width > 0 ? Int(visibleSize.width) : session.stats.width
                            let h = visibleSize.height > 0 ? Int(visibleSize.height) : session.stats.height
                            Text("\(w)×\(h) · \(Int(session.stats.fps.rounded())) fps")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("Connection details")
                .popover(isPresented: $showsConnectionDetails) {
                    MacConnectionDetails(
                        hostName: model.activeHost?.displayName ?? "Screen Sharing",
                        transportConnected: {
                            if case .connected = session.state { return true }
                            return false
                        }(),
                        receivingVideo: session.latestFrame != nil,
                        readiness: MacInputReadiness.resolve(
                            connected: { if case .connected = session.state { return true }; return false }(),
                            locked: false,
                            choosingApp: false,
                            receivingVideo: session.latestFrame != nil,
                            viewOnly: effectiveViewOnly
                        ),
                        keyboardFocused: true,
                        unavailable: ["File transfer", "Terminal", "Remote audio"]
                    )
                }
            }
            if session.screens.count > 1 {
                ToolbarItem(placement: .automatic) {
                    Menu("Displays") {
                        Button {
                            session.selectScreen(nil)
                        } label: {
                            HStack {
                                Text("All Displays")
                                if session.selectedScreenID == nil { Image(systemName: "checkmark") }
                            }
                        }
                        ForEach(Array(session.screens.enumerated()), id: \.element.id) { idx, screen in
                            Button {
                                session.selectScreen(screen.id)
                            } label: {
                                HStack {
                                    Text(screen.displayTitle(index: idx))
                                    if session.selectedScreenID == screen.id { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        preferences.displayModeRaw = DisplayMappingEngine.DisplayMode.fitDisplay.rawValue
                    } label: {
                        Label("Fit Display", systemImage: displayMode == .fitDisplay ? "checkmark" : "rectangle.inset.filled")
                    }
                    Button {
                        preferences.displayModeRaw = DisplayMappingEngine.DisplayMode.fillScreen.rawValue
                    } label: {
                        Label("Fill Window", systemImage: displayMode == .fillScreen ? "checkmark" : "arrow.up.left.and.arrow.down.right")
                    }
                    Button {
                        preferences.displayModeRaw = DisplayMappingEngine.DisplayMode.actualSize.rawValue
                    } label: {
                        Label("Actual Size", systemImage: displayMode == .actualSize ? "checkmark" : "1.magnifyingglass")
                    }
                    Divider()
                    Button("Screen AI…") { showsScreenAI = true }
                        .disabled(session.latestFrame == nil)
                    Button("Save Screenshot…", action: captureScreenshot)
                        .disabled(session.latestFrame == nil)
                    Toggle("Show live stats", isOn: $showsStats)
                } label: {
                    Label(displaySizingShortTitle, systemImage: "rectangle.inset.filled")
                }
                .help("Display scaling, screenshot, and stats")
            }
            if MacDistributionPolicy.allowsRemoteChanges {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        let biometry = MacUnlockCredentialStore.currentBiometry
                        if !model.currentPassword.isEmpty && model.activeHost?.authMode == .macAccount {
                            Button("Unlock Mac with \(biometry.displayName)…") {
                                confirmBiometricUnlock = true
                            }
                            Divider()
                        }
                        Button("Mission Control") {
                            session.sendKeyCombo(keySym: RFBKeySymMapper.upArrow, modifiers: [RFBKeySymMapper.controlLeft])
                        }
                        Button("Previous Desktop (⌃←)") {
                            session.sendKeyCombo(keySym: RFBKeySymMapper.leftArrow, modifiers: [RFBKeySymMapper.controlLeft])
                        }
                        Button("Next Desktop (⌃→)") {
                            session.sendKeyCombo(keySym: RFBKeySymMapper.rightArrow, modifiers: [RFBKeySymMapper.controlLeft])
                        }
                        Button("Spotlight") {
                            session.sendKeyCombo(keySym: 0x20, modifiers: [RFBKeySymMapper.commandLeft])
                        }
                        Button("Switch Apps (⌘Tab)") {
                            session.sendKeyCombo(keySym: RFBKeySymMapper.tab, modifiers: [RFBKeySymMapper.commandLeft])
                        }
                        Button("Paste Clipboard (⌘V)") {
                            if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                                session.sendClipboard(text)
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(250))
                                    session.sendKeyCombo(keySym: 0x76, modifiers: [RFBKeySymMapper.commandLeft])
                                    model.showClipboardToast("Pasted clipboard to remote Mac")
                                }
                            } else {
                                model.showClipboardToast("Clipboard is empty")
                            }
                        }
                        Divider()
                        Button("Lock Remote Mac") {
                            session.sendKeyCombo(keySym: 0x71, modifiers: [RFBKeySymMapper.controlLeft, RFBKeySymMapper.commandLeft])
                        }
                        Button("Sleep Remote Display") {
                            session.sendKeyCombo(keySym: 0x71, modifiers: [RFBKeySymMapper.controlLeft, RFBKeySymMapper.commandLeft])
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(350))
                                session.sendKeyCombo(keySym: RFBKeySymMapper.escape)
                                model.showClipboardToast("Locked & slept remote display")
                            }
                        }
                    } label: {
                        Label("Shortcuts", systemImage: "command")
                    }
                    .help("Send macOS shortcuts to the remote Mac")
                    .disabled(effectiveViewOnly)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Responsiveness", selection: $session.qualityMode) {
                        Text("Fastest (Uncapped)").tag(RFBQualityMode.sharp)
                        Text("Balanced").tag(RFBQualityMode.balanced)
                        Text("Data Saver (~15 fps)").tag(RFBQualityMode.lowBandwidth)
                    }
                } label: {
                    Label("Quality", systemImage: "gauge.with.dots.needle.67percent")
                }
                .help("Adjust Screen Sharing update responsiveness")
            }
            if MacDistributionPolicy.allowsRemoteChanges {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if effectiveViewOnly {
                            model.showClipboardToast("View Only is enabled")
                        } else if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                            session.sendClipboard(text)
                            model.showClipboardToast("Sent clipboard to remote Mac")
                        } else {
                            model.showClipboardToast("Clipboard is empty")
                        }
                    } label: {
                        Label("Send Clipboard", systemImage: "doc.on.clipboard")
                    }
                    .help("Send this Mac’s clipboard to the remote Mac")
                    .disabled(effectiveViewOnly)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    guard MacDistributionPolicy.allowsRemoteChanges else { return }
                    session.isViewOnly.toggle()
                } label: {
                    Label(effectiveViewOnly ? "View Only" : "Control Active",
                          systemImage: effectiveViewOnly ? "eye" : "cursorarrow.click")
                }
                .disabled(!MacDistributionPolicy.allowsRemoteChanges)
                .help(!MacDistributionPolicy.allowsRemoteChanges
                      ? "App Store edition is View Only"
                      : (session.isViewOnly ? "Click to enable remote control" : "Click to switch to View Only"))
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsScreenAI = true
                } label: {
                    Label("Screen AI", systemImage: "sparkles")
                }
                .disabled(session.latestFrame == nil)
                .help("Read text, ask about, or translate the remote screen")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    session.requestFullRefresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Request a full screen refresh")
            }
        }
    }

    private var displaySizingShortTitle: String {
        switch displayMode {
        case .fitDisplay: return "Fit"
        case .fillScreen: return "Fill"
        case .actualSize: return "1:1"
        }
    }

    private var rfbLiveStats: some View {
        let visibleSize = session.visibleDesktopRect.size
        let w = visibleSize.width > 0 ? Int(visibleSize.width) : session.stats.width
        let h = visibleSize.height > 0 ? Int(visibleSize.height) : session.stats.height
        return HStack(spacing: 12) {
            SessionToolbarMetric(
                label: "FPS",
                value: "\(Int(session.stats.fps.rounded()))"
            )
            SessionToolbarMetric(
                label: "Stream",
                value: w > 0 && h > 0 ? "\(w)×\(h)" : "—"
            )
            SessionToolbarMetric(
                label: "Protocol",
                value: "RFB"
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .sessionToolbarClusterChrome()
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Screen Sharing statistics")
    }

    private func performBiometricUnlock() {
        guard MacDistributionPolicy.allowsRemoteChanges,
              !effectiveViewOnly,
              !model.currentPassword.isEmpty else { return }
        let targetHostID = model.activeHost?.id
        let hostName = model.activeHost?.displayName ?? "your Mac"
        let password = model.currentPassword
        let biometry = MacUnlockCredentialStore.currentBiometry
        Task { @MainActor in
            do {
                try await MacUnlockCredentialStore.authenticateDeviceOwner(
                    reason: "Unlock \(hostName)"
                )
                guard model.activeHost?.id == targetHostID,
                      !effectiveViewOnly,
                      case .connected = session.state else { return }
                session.sendText(password)
                try? await Task.sleep(for: .milliseconds(60))
                session.sendKeyCombo(keySym: RFBKeySymMapper.returnKey)
                model.showClipboardToast("Sent unlock via \(biometry.displayName)")
            } catch MacUnlockCredentialStore.AuthError.cancelled {
                // Dismissed.
            } catch {
                model.showClipboardToast(error.localizedDescription)
            }
        }
    }

    private func captureScreenshot() {
        guard let cgImage = session.latestFrame else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Vamp Screen Sharing Screenshot.png"
        panel.title = "Save Screenshot"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                let ok = await Task.detached(priority: .userInitiated) {
                    let rep = NSBitmapImageRep(cgImage: cgImage)
                    guard let data = rep.representation(using: .png, properties: [:]) else { return false }
                    do {
                        try data.write(to: url, options: .atomic)
                        return true
                    } catch {
                        return false
                    }
                }.value
                model.showClipboardToast(ok ? "Screenshot saved" : "Couldn’t save screenshot")
            }
        }
    }

    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func errorTip(for message: String, isSSH: Bool) -> String {
        let lower = message.lowercased()
        if isSSH {
            if lower.contains("sign-in") || lower.contains("authentication") {
                return "Tip: Confirm Remote Login is enabled on the Mac and Vamp Control’s public key is in ~/.ssh/authorized_keys (or switch to SSH Password)."
            }
            return "Tip: Make sure Remote Login is on in System Settings → General → Sharing, or skip SSH on Wi-Fi / Tailscale."
        }
        if lower.contains("sign-in") || lower.contains("username") || lower.contains("password") {
            return "Tip: Use your Mac’s short account username (run `whoami` in Terminal, not your Apple ID email) and verify your user is allowed under Screen Sharing → ⓘ."
        }
        if lower.contains("refused") || lower.contains("5900") {
            return "Tip: Open System Settings → General → Sharing on the remote Mac and turn on Screen Sharing (turn off Remote Management if it’s enabled)."
        }
        return "Tip: Make sure the remote Mac is awake on the same Wi-Fi or Tailscale network, and Screen Sharing is turned on."
    }

    private var statusOverlay: some View {
        VStack(spacing: 14) {
            if let error = model.tunnelError {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.orange)
                Text("SSH Tunnel Failed").font(.headline)
                Text(error).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440)
                Text(errorTip(for: error, isSSH: true))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                HStack(spacing: 10) {
                    Button("Edit Connection") { showsEditSheet = true }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                    Button("Try Again") { model.retry() }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .primary))
                    Button("Back to Macs") { model.disconnect() }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
                        .keyboardShortcut(.cancelAction)
                }
            } else if case .failed(let message) = session.state {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.orange)
                Text(model.didMarkConnected
                     ? "Lost the connection to \(model.activeHost?.displayName ?? "Mac")"
                     : "Couldn’t connect to \(model.activeHost?.displayName ?? "Mac")").font(.headline)
                Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440)
                Text(errorTip(for: message, isSSH: false))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                HStack(spacing: 10) {
                    Button("Edit Credentials") { showsEditSheet = true }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                    Button(model.didMarkConnected ? "Reconnect" : "Try Again") { model.retry() }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .primary))
                    Button("Back to Macs") { model.disconnect() }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
                        .keyboardShortcut(.cancelAction)
                }
            } else {
                ProgressView()
                Text(model.tunnelStatus ?? (session.state == .authenticating ? "Signing in to Screen Sharing…" : "Connecting to Screen Sharing…"))
                    .font(.headline)
                Button("Cancel") { model.disconnect() }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(28)
    }
}

/// Sheet in Vamp Control macOS for connecting to built-in macOS Screen Sharing / VNC Macs.
struct MacScreenSharingConnectSheet: View {
    @ObservedObject var model: MacScreenSharingSessionModel
    @ObservedObject private var library: ScreenSharingLibraryViewModel
    let editingHost: SavedScreenSharingHost?
    let allowsNewSession: () -> Bool
    let onSessionBlocked: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var displayName = ""
    @State private var bonjourServiceName: String?
    @State private var authMode: RFBAuthMode = .macAccount
    @State private var username = ""
    @State private var password = ""
    @State private var rememberPassword = true
    @State private var viewOnly = !MacDistributionPolicy.allowsRemoteChanges
    @State private var useSSHTunnel = false
    @State private var sshHost = ""
    @State private var sshPort = "22"
    @State private var sshUsername = ""
    @State private var sshUseKeyAuth = true
    @State private var sshPassword = ""
    @State private var copiedSSHKey = false
    @State private var showsSetupGuide = false
    @State private var errorMessage: String?

    init(
        model: MacScreenSharingSessionModel,
        initialAddress: String = "",
        editingHost: SavedScreenSharingHost? = nil,
        initialPassword: String? = nil,
        allowsNewSession: @escaping () -> Bool,
        onSessionBlocked: @escaping () -> Void
    ) {
        self.model = model
        self._library = ObservedObject(wrappedValue: model.library)
        self.editingHost = editingHost
        self.allowsNewSession = allowsNewSession
        self.onSessionBlocked = onSessionBlocked
        if let editingHost {
            let formatted = editingHost.port == 5900 ? editingHost.hostname : "\(editingHost.hostname):\(editingHost.port)"
            _address = State(initialValue: formatted)
            _displayName = State(initialValue: editingHost.displayName)
            _bonjourServiceName = State(initialValue: editingHost.bonjourServiceName)
            _authMode = State(initialValue: editingHost.authMode)
            _username = State(initialValue: editingHost.username)
            _password = State(initialValue: initialPassword ?? model.library.savedPassword(for: editingHost.id) ?? "")
            _rememberPassword = State(initialValue: editingHost.remembersPassword)
            _viewOnly = State(initialValue: editingHost.viewOnly || !MacDistributionPolicy.allowsRemoteChanges)
            _useSSHTunnel = State(initialValue: editingHost.sshTunnel?.enabled == true)
            _sshHost = State(initialValue: editingHost.sshTunnel?.sshHost ?? "")
            _sshPort = State(initialValue: String(editingHost.sshTunnel?.sshPort ?? 22))
            _sshUsername = State(initialValue: editingHost.sshTunnel?.sshUsername ?? "")
            _sshUseKeyAuth = State(initialValue: editingHost.sshTunnel?.usePublicKeyAuth ?? true)
            _sshPassword = State(initialValue: SSHTunnelKeyStore.loadSSHPassword(for: editingHost.id) ?? "")
        } else {
            _address = State(initialValue: initialAddress)
        }
    }

    private var parsedSSHPort: UInt16? {
        let trimmed = sshPort.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 22 }
        guard let port = UInt16(trimmed), port > 0 else { return nil }
        return port
    }

    private var effectiveSSHUser: String {
        let explicit = sshUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return explicit }
        return authMode == .macAccount ? username.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    private var canConnect: Bool {
        guard SavedScreenSharingHost.parseAddress(address) != nil else { return false }
        switch authMode {
        case .macAccount:
            guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty else { return false }
        case .vncPassword:
            guard !password.isEmpty else { return false }
        case .none:
            break
        }
        if useSSHTunnel {
            let trimmedHost = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedHost.isEmpty && SavedScreenSharingHost.parseAddress(trimmedHost) == nil { return false }
            guard parsedSSHPort != nil, !effectiveSSHUser.isEmpty else { return false }
            if !sshUseKeyAuth && sshPassword.isEmpty { return false }
        }
        return true
    }

    private var authHint: String {
        switch authMode {
        case .macAccount:
            return "Recommended for macOS: use your Mac’s short username (run `whoami` in Terminal — not your Apple ID email) and regular Mac login password."
        case .vncPassword:
            return "Only if you enabled “VNC viewers may control screen with password” in macOS Screen Sharing → ⓘ (or for Linux/Raspberry Pi VNC)."
        case .none:
            return "Only for passwordless third-party VNC servers on a trusted private network."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(editingHost == nil ? "macOS Screen Sharing" : "Edit Screen Sharing Mac")
                        .font(.title3.weight(.semibold))
                    Text("Connect straight to any Mac with Screen Sharing turned on — no companion app needed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Quick-pick saved & nearby Macs
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Nearby & saved Macs")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                library.refresh()
                            } label: {
                                Label("Look again", systemImage: "arrow.clockwise")
                                    .font(.caption)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }

                        if !library.savedHosts.isEmpty || !library.unsavedNearbyHosts.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(library.savedHosts) { saved in
                                        Button {
                                            if !allowsNewSession() {
                                                dismiss()
                                                onSessionBlocked()
                                                return
                                            }
                                            let pw = library.savedPassword(for: saved.id) ?? ""
                                            if !pw.isEmpty || saved.authMode == .none {
                                                dismiss()
                                                model.connect(host: saved, password: pw)
                                            } else {
                                                populate(from: saved)
                                            }
                                        } label: {
                                            Label(saved.displayName, systemImage: "display")
                                        }
                                        .buttonStyle(.bordered)
                                        .contextMenu {
                                            Button("Edit Details") { populate(from: saved) }
                                            Button("Forget Mac", role: .destructive) { library.forgetHost(saved.id) }
                                        }
                                    }
                                    ForEach(library.unsavedNearbyHosts) { nearby in
                                        Button {
                                            address = nearby.port == 5900 ? nearby.connectHost : "\(nearby.connectHost):\(nearby.port)"
                                            displayName = nearby.displayName
                                            bonjourServiceName = nearby.displayName
                                            errorMessage = nil
                                        } label: {
                                            Label("\(nearby.displayName) (Nearby)", systemImage: "dot.radiowaves.left.and.right")
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }
                        } else {
                            Text("No Screen Sharing Macs detected on this Wi-Fi yet. Turn on Screen Sharing on your Mac or enter its IP / Tailscale address below.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Expandable 3-step setup guide & tips
                    DisclosureGroup("3-step Mac setup & tips (no Mac app needed)", isExpanded: $showsSetupGuide) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("1. On the remote Mac, open System Settings → General → Sharing and turn on Screen Sharing.")
                            Text("2. Click ⓘ and confirm “Allow access for” includes your Mac account (if Remote Management is on, turn it off first).")
                            Text("3. Copy the vnc:// address shown in Screen Sharing → ⓘ (or use a Tailscale 100.x IP), and sign in with your Mac short username (`whoami` in Terminal, or Finder → Go → Home ⇧⌘H).")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                    }
                    .font(.caption.weight(.semibold))
                    .padding(10)
                    .macCard(radius: 10)

                    Form {
                        TextField("Address (IP, .local, vnc://, or Tailscale)", text: $address)
                        TextField("Display Name (optional)", text: $displayName)
                        Picker("Authentication", selection: $authMode) {
                            Text("Mac Account").tag(RFBAuthMode.macAccount)
                            Text("VNC Password").tag(RFBAuthMode.vncPassword)
                            Text("None").tag(RFBAuthMode.none)
                        }
                        Text(authHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if authMode == .macAccount {
                            TextField("Mac Short Username (e.g. alex)", text: $username)
                        }
                        if authMode != .none {
                            SecureField(authMode == .macAccount ? "Mac Login Password" : "VNC Password", text: $password)
                            Toggle("Save password in Keychain", isOn: $rememberPassword)
                        }
                        Toggle("View only", isOn: $viewOnly)
                            .disabled(!MacDistributionPolicy.allowsRemoteChanges)

                        Toggle("Connect over SSH Tunnel (optional)", isOn: $useSSHTunnel)
                        if useSSHTunnel {
                            Text("Skip on home Wi-Fi or Tailscale. Only needed if port 5900 is blocked.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("SSH Host (blank = Mac address)", text: $sshHost)
                            TextField("SSH Username", text: $sshUsername)
                            TextField("SSH Port", text: $sshPort)
                            Picker("SSH Auth", selection: $sshUseKeyAuth) {
                                Text("Ed25519 Key").tag(true)
                                Text("SSH Password").tag(false)
                            }
                            if sshUseKeyAuth {
                                Button(copiedSSHKey ? "Public Key Copied ✓" : "Copy Vamp Control Public Key") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(SSHTunnelKeyStore.authorizedKeysLine(), forType: .string)
                                    copiedSSHKey = true
                                }
                                Text("Enable Remote Login on the Mac and paste this key into ~/.ssh/authorized_keys.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                SecureField("SSH Password", text: $sshPassword)
                            }
                        }
                    }
                    .formStyle(.grouped)
                }
            }
            .frame(maxHeight: 460)

            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Text("Direct private RFB · passwords stay in Keychain")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Connect") { submit() }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .primary))
                    .disabled(!canConnect)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(MacBrand.pageBackdrop)
        .onAppear {
            library.start()
            library.refresh()
        }
    }

    private func populate(from saved: SavedScreenSharingHost) {
        address = saved.port == 5900 ? saved.hostname : "\(saved.hostname):\(saved.port)"
        displayName = saved.displayName
        bonjourServiceName = saved.bonjourServiceName
        authMode = saved.authMode
        username = saved.username
        password = library.savedPassword(for: saved.id) ?? ""
        rememberPassword = saved.remembersPassword
        viewOnly = saved.viewOnly || !MacDistributionPolicy.allowsRemoteChanges
        useSSHTunnel = saved.sshTunnel?.enabled == true
        sshHost = saved.sshTunnel?.sshHost ?? ""
        sshPort = String(saved.sshTunnel?.sshPort ?? 22)
        sshUsername = saved.sshTunnel?.sshUsername ?? ""
        sshUseKeyAuth = saved.sshTunnel?.usePublicKeyAuth ?? true
        sshPassword = SSHTunnelKeyStore.loadSSHPassword(for: saved.id) ?? ""
    }

    private func submit() {
        guard allowsNewSession() else {
            dismiss()
            onSessionBlocked()
            return
        }
        guard let parsed = SavedScreenSharingHost.parseAddress(address) else {
            errorMessage = "Enter a valid IP address, .local name, vnc://, or Tailscale host."
            return
        }
        if authMode == .macAccount && username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errorMessage = "Enter your Mac’s short account username (run `whoami` in Terminal if unsure)."
            return
        }
        if authMode != .none && password.isEmpty {
            errorMessage = authMode == .macAccount ? "Enter your Mac login password." : "Enter your VNC password."
            return
        }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? parsed.hostname
            : displayName.trimmingCharacters(in: .whitespacesAndNewlines)

        let tunnel: SSHTunnelConfiguration?
        if useSSHTunnel {
            let trimmedSSH = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedSSHHost: String
            if trimmedSSH.isEmpty {
                resolvedSSHHost = parsed.hostname
            } else if let parsedSSH = SavedScreenSharingHost.parseAddress(trimmedSSH) {
                resolvedSSHHost = parsedSSH.hostname
            } else {
                errorMessage = "Enter a valid SSH host address."
                return
            }
            guard let resolvedSSHPort = parsedSSHPort else {
                errorMessage = "Enter a valid SSH port (1–65535)."
                return
            }
            guard !effectiveSSHUser.isEmpty else {
                errorMessage = "Enter your SSH username."
                return
            }
            if !sshUseKeyAuth && sshPassword.isEmpty {
                errorMessage = "Enter your SSH password or switch to Ed25519 Key."
                return
            }
            tunnel = SSHTunnelConfiguration(
                enabled: true,
                sshHost: resolvedSSHHost,
                sshPort: resolvedSSHPort,
                sshUsername: effectiveSSHUser,
                usePublicKeyAuth: sshUseKeyAuth,
                remoteTargetHost: "127.0.0.1",
                remoteTargetPort: parsed.port
            )
        } else {
            tunnel = nil
        }

        let host = SavedScreenSharingHost(
            id: editingHost?.id ?? UUID(),
            displayName: name,
            hostname: parsed.hostname,
            port: parsed.port,
            username: authMode == .macAccount ? username.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            authMode: authMode,
            remembersPassword: authMode == .none ? false : rememberPassword,
            bonjourServiceName: bonjourServiceName,
            viewOnly: viewOnly || !MacDistributionPolicy.allowsRemoteChanges,
            sshTunnel: tunnel
        )
        if useSSHTunnel && !sshUseKeyAuth && !sshPassword.isEmpty {
            SSHTunnelKeyStore.saveSSHPassword(sshPassword, for: host.id)
        } else if !useSSHTunnel || sshUseKeyAuth {
            SSHTunnelKeyStore.deleteSSHPassword(for: host.id)
        }
        dismiss()
        model.connect(host: host, password: authMode == .none ? "" : password)
    }
}
