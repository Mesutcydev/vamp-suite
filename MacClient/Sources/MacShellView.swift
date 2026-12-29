import AppKit
import SwiftUI
import SharedModels

/// Root view of the Mac client window. Shows the hosts list while idle and
/// swaps to the streaming session view once a connection is underway.
///
/// The `ClientReconnectCoordinator` is owned here (not in the session view) so
/// it survives a transient `.error` phase: the session view stays mounted for
/// the whole reconnect window, and only unmounts once the session is genuinely
/// over (`.idle`). Otherwise unmounting the session view on `.error` would tear
/// down the very coordinator responsible for recovering the connection.
struct MacShellView: View {
    @ObservedObject var environment: ClientAppEnvironment
    @ObservedObject private var coordinator: ClientSessionCoordinator
    @StateObject private var reconnectCoordinator: ClientReconnectCoordinator
    @ObservedObject var assistant: MacAssistantSession
    @ObservedObject var screenSharing: MacScreenSharingSessionModel
    @ObservedObject private var nicknames = MacHostNicknameStore.shared

    let initialTarget: MacSessionWindowTarget?

    /// Latches once a session reaches `.receiving`, so a subsequent transient
    /// `.error`/`.connecting`/`.negotiating` keeps showing the session view
    /// (with the reconnect overlay) instead of flickering back to the hosts list.
    /// Cleared when the session ends (`.idle`).
    @State private var hasStreamedThisSession = false
    @State private var didApplyInitialTarget = false
    @State private var initialTargetTask: Task<Void, Never>?
    @State private var owningWindowBox = MacShellOwningWindowBox()
    @State private var registeredHostKey: String?

    @AppStorage("client.onboarding.completed") private var onboardingCompleted = false
    @AppStorage(MacAppearanceTheme.storageKey) private var appearanceThemeRaw = MacAppearanceTheme.system.rawValue
    @State private var showOnboarding = false

    /// Free 15-minute daily allowance and the Vamp Pro unlock that removes it (store builds only).
    @ObservedObject var usage: DailyStreamingUsage
    @ObservedObject var unlock: StreamingUnlockStore
    @State private var showsPaywall = false
    @State private var floatsOnTop = false

    init(
        environment: ClientAppEnvironment,
        assistant: MacAssistantSession,
        screenSharing: MacScreenSharingSessionModel,
        usage: DailyStreamingUsage,
        unlock: StreamingUnlockStore,
        initialTarget: MacSessionWindowTarget? = nil
    ) {
        self.environment = environment
        self.assistant = assistant
        self.screenSharing = screenSharing
        self.usage = usage
        self.unlock = unlock
        self.initialTarget = initialTarget
        self.coordinator = environment.sessionCoordinator
        _reconnectCoordinator = StateObject(wrappedValue: ClientReconnectCoordinator(
            webRTCSessionManager: environment.webRTCSessionManager,
            signalingService: environment.signalingService,
            displayLayoutViewModel: environment.displayLayoutViewModel,
            isMacClient: true
        ))
    }

    /// Whether to show the live session view rather than the hosts list.
    private var showsSession: Bool {
        switch coordinator.phase {
        case .receiving, .waitingForMedia:
            return true
        case .connecting, .signalingConnected, .negotiating, .error:
            // Mid-reconnect after a session that already streamed: stay put.
            return hasStreamedThisSession
        case .idle:
            // Reconnect rebuilds the transport by calling disconnect(), which
            // briefly publishes `.idle`. Keep this view mounted so its reconnect
            // observers and callbacks survive that implementation detail.
            return hasStreamedThisSession && reconnectIsActive
        }
    }

    /// Unified active-stream flag driving the Daily Streaming Usage timer across
    /// Sync, Reconnect, Assistant, and Screen Sharing (RFB).
    private var hasAnyActiveStream: Bool {
        showsSession || reconnectIsActive || assistant.connected != nil || screenSharing.isConnectedOrConnecting
    }

    /// Store builds stop new sessions once the free 15 minutes are used; website builds are never gated.
    private var allowsNewSession: Bool {
        !StreamingUnlockStore.isEnforced || unlock.isEffectivelyUnlocked || usage.hasTimeRemaining
    }

    private var reconnectIsActive: Bool {
        reconnectCoordinator.isReconnecting || coordinator.isReconnectInProgress
    }

    /// A live stream fills the window with black video. The title bar sits
    /// directly above it, so it has to switch to the dark appearance too —
    /// otherwise the session's own dark toolbar chrome sits under a bright
    /// system title bar and the top of the window reads as a seam.
    private var showsStreamChrome: Bool {
        assistant.connected != nil || screenSharing.isConnectedOrConnecting || showsSession
    }

    private var effectiveColorScheme: ColorScheme? {
        if showsStreamChrome { return .dark }
        return MacAppearanceTheme(rawValue: appearanceThemeRaw)?.preferredColorScheme
    }

    var body: some View {
        Group {
            if screenSharing.isConnectedOrConnecting {
                MacScreenSharingRemoteView(model: screenSharing)
            } else if assistant.connected != nil {
                MacAssistantRemoteView(model: assistant)
            } else if showsSession {
                MacRemoteSessionView(
                    environment: environment,
                    reconnectCoordinator: reconnectCoordinator,
                    floatsOnTop: $floatsOnTop,
                    initialDisplayID: initialTarget?.displayID
                )
            } else {
                MacHostsScreen(environment: environment, assistant: assistant, screenSharing: screenSharing,
                               allowsNewSession: { allowsNewSession },
                               onSessionBlocked: { showsPaywall = true })
            }
        }
        .tint(MacBrand.accent)
        .focusedSceneObject(assistant)
        .focusedSceneObject(screenSharing)
        .focusedSceneValue(\.remoteFloatsOnTop, showsStreamChrome ? $floatsOnTop : nil)
        .background(MacClientWindowConfigurator(
            extendsUnderTitleBar: !showsStreamChrome,
            hidesNativeTitle: true,
            floatsOnTop: showsStreamChrome && floatsOnTop
        ))
        .onChange(of: showsStreamChrome) { active in
            if !active && floatsOnTop { floatsOnTop = false }
        }
        .preferredColorScheme(effectiveColorScheme)
        // Keep the title for Window menus and accessibility. The toolbar's host
        // status already names the remote Mac, so do not repeat it in the bar.
        .navigationTitle(showsStreamChrome ? windowTitle : "")
        .sheet(isPresented: $showsPaywall) {
            MacStreamingPaywallView(unlock: unlock, usage: usage, onDismiss: { showsPaywall = false })
        }
        .onChange(of: usage.secondsUsedToday) { _ in
            // The cap ends a live session and presents Vamp Pro in its place.
            guard StreamingUnlockStore.isEnforced, !unlock.isEffectivelyUnlocked, !usage.hasTimeRemaining,
                  hasAnyActiveStream else { return }
            if assistant.connected != nil { assistant.disconnect() }
            if screenSharing.isConnectedOrConnecting { screenSharing.disconnect() }
            Task { await coordinator.endSession() }
            showsPaywall = true
        }
        .onChange(of: hasAnyActiveStream) { active in
            syncUsageTimer(active: active)
        }
        .background(MacShellWindowAccessor(box: owningWindowBox) {
            updateRegisteredSessionWindow()
        })
        .onChange(of: screenSharing.activeHost?.id) { id in
            updateRegisteredSessionWindow()
            guard id != nil else { return }
            guard allowsNewSession else {
                screenSharing.disconnect()
                showsPaywall = true
                return
            }
            syncUsageTimer(active: hasAnyActiveStream)
        }
        .onChange(of: assistant.connected?.id) { id in
            guard id != nil else { return }
            guard allowsNewSession else {
                assistant.disconnect()
                showsPaywall = true
                return
            }
            syncUsageTimer(active: hasAnyActiveStream)
        }
        .onChange(of: coordinator.phase) { phase in
            switch phase {
            case .receiving:
                hasStreamedThisSession = true
            case .idle:
                if !reconnectIsActive {
                    hasStreamedThisSession = false
                }
            default:
                break
            }
            updateRegisteredSessionWindow()
            syncUsageTimer(active: hasAnyActiveStream)
        }
        .onChange(of: reconnectCoordinator.isReconnecting) { isReconnecting in
            if !isReconnecting,
               !coordinator.isReconnectInProgress,
               coordinator.phase == .idle {
                hasStreamedThisSession = false
            }
        }
        .onChange(of: coordinator.isReconnectInProgress) { isReconnecting in
            if !isReconnecting,
               !reconnectCoordinator.isReconnecting,
               coordinator.phase == .idle || coordinator.phase == .error {
                hasStreamedThisSession = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            handleSystemWake()
        }
        .sheet(isPresented: $showOnboarding) {
            MacOnboardingView(fingerprint: environment.clientIdentity.publicKeyFingerprint) {
                onboardingCompleted = true
                showOnboarding = false
            }
            .interactiveDismissDisabled()
        }
        .onAppear {
            if !onboardingCompleted { showOnboarding = true }
            syncUsageTimer(active: hasAnyActiveStream)
            updateRegisteredSessionWindow()
            applyInitialTargetIfNeeded()
        }
        .onDisappear {
            initialTargetTask?.cancel()
            initialTargetTask = nil
            if let key = registeredHostKey {
                MacActiveSessionWindowTracker.shared.unregister(key: key, window: owningWindowBox.window)
                registeredHostKey = nil
            }
        }
    }

    private func updateRegisteredSessionWindow() {
        let newKey: String?
        if let vncID = screenSharing.activeHost?.id {
            newKey = "rfb:\(vncID.uuidString)"
        } else if coordinator.phase != .idle, let hostID = coordinator.lastEndpoint?.metadata.hostID {
            newKey = "sync:\(hostID.uuidString)"
        } else {
            newKey = nil
        }
        guard newKey != registeredHostKey else { return }
        if let oldKey = registeredHostKey {
            MacActiveSessionWindowTracker.shared.unregister(key: oldKey, window: owningWindowBox.window)
        }
        registeredHostKey = newKey
        if let newKey, let window = owningWindowBox.window {
            MacActiveSessionWindowTracker.shared.register(key: newKey, window: window)
        }
    }

    private func syncUsageTimer(active: Bool) {
        if active {
            if allowsNewSession {
                usage.startSession()
            }
        } else {
            usage.stopSession()
        }
    }

    /// Fast-reconnect hook when this Mac wakes from sleep so stale TCP/WebRTC/RFB
    /// sockets recover immediately rather than waiting on multi-second timeouts.
    private func handleSystemWake() {
        if hasStreamedThisSession {
            if reconnectCoordinator.isReconnecting {
                reconnectCoordinator.retryNow()
            } else if coordinator.phase == .error || coordinator.phase == .waitingForMedia {
                Task { try? await coordinator.forceReconnectLast() }
            } else if coordinator.phase == .receiving {
                coordinator.sendConnectionProbe()
            }
        }
        if screenSharing.isConnectedOrConnecting {
            if case .failed = screenSharing.rfbSession.state {
                screenSharing.retry()
            } else {
                screenSharing.rfbSession.requestFullRefresh()
            }
        }
        if assistant.connected != nil {
            Task { _ = await assistant.refreshStatus() }
        }
    }

    private func applyInitialTargetIfNeeded() {
        guard !didApplyInitialTarget, let target = initialTarget else { return }
        didApplyInitialTarget = true
        if target.kind == .screenSharing, let hostID = target.hostID,
           let saved = screenSharing.library.savedHosts.first(where: { $0.id == hostID }) {
            let trackerKey = "rfb:\(hostID.uuidString)"
            if let existing = MacActiveSessionWindowTracker.shared.existingWindow(for: trackerKey, excluding: owningWindowBox.window) {
                focusExistingWindow(existing)
                return
            }
            let password = screenSharing.library.savedPassword(for: saved.id) ?? ""
            if !password.isEmpty || saved.authMode == .none {
                screenSharing.connect(host: saved, password: password)
            }
            return
        }
        guard target.kind == .syncSession, let hostID = target.hostID else { return }
        let trackerKey = "sync:\(hostID.uuidString)"
        if let existing = MacActiveSessionWindowTracker.shared.existingWindow(for: trackerKey, excluding: owningWindowBox.window) {
            focusExistingWindow(existing)
            return
        }
        initialTargetTask?.cancel()
        initialTargetTask = Task { @MainActor in
            await environment.sharedHostsViewModel.start()
            // Bonjour discovery may take a moment after opening a detached window; wait briefly for target hostID.
            var resolvedRow = environment.sharedHostsViewModel.displayHosts.first(where: { $0.endpoint.metadata.hostID == hostID })
            var remainingAttempts = 25
            while resolvedRow == nil && remainingAttempts > 0 && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                resolvedRow = environment.sharedHostsViewModel.displayHosts.first(where: { $0.endpoint.metadata.hostID == hostID })
                remainingAttempts -= 1
            }
            guard !Task.isCancelled, let row = resolvedRow else { return }
            if let existing = MacActiveSessionWindowTracker.shared.existingWindow(for: trackerKey, excluding: owningWindowBox.window) {
                focusExistingWindow(existing)
                return
            }
            let prefs = MacConnectionPreferenceStore().load(for: MacHostNicknameStore.key(for: row.endpoint))
            let preset = prefs.resolvedQualityPreset(
                fallback: environment.effectivePreferredQualityPreset,
                supportsUltra: environment.isUltraQualityEntitled
            )
            await coordinator.connect(to: row.endpoint, qualityPreset: preset)
            updateRegisteredSessionWindow()
        }
    }

    private func focusExistingWindow(_ window: NSWindow) {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        window.makeKeyAndOrderFront(nil)
        owningWindowBox.window?.close()
    }

    /// A Mac the user renamed must stay renamed once connected, not revert to
    /// whatever the host advertises.
    private var connectedHostDisplayName: String? {
        if let endpoint = coordinator.lastEndpoint {
            return nicknames.displayName(for: endpoint)
        }
        return coordinator.connectedHostName
    }

    private var windowTitle: String {
        if let vncHost = screenSharing.activeHost {
            return "\(vncHost.displayName) — Vamp Control"
        }
        if let session = assistant.connected {
            return "\(session.displayName) — Vamp Control"
        }
        switch coordinator.phase {
        case .receiving:
            if let name = connectedHostDisplayName {
                return "\(name) — Vamp Control"
            }
            return "Vamp Control"
        case .connecting, .signalingConnected, .negotiating, .waitingForMedia:
            return "Connecting… — Vamp Control"
        case .idle, .error:
            return "Vamp Control"
        }
    }
}

/// Tracks active session windows per host so "Open in New Window" focuses an existing
/// window instead of creating duplicate simultaneous connections to the same Mac.
@MainActor
private final class MacActiveSessionWindowTracker {
    static let shared = MacActiveSessionWindowTracker()

    private final class Entry {
        weak var window: NSWindow?
        init(window: NSWindow) { self.window = window }
    }

    private var entries: [String: Entry] = [:]

    func register(key: String, window: NSWindow) {
        pruneDead()
        entries[key] = Entry(window: window)
    }

    func unregister(key: String, window: NSWindow?) {
        guard let existing = entries[key] else { return }
        if existing.window == nil || (window != nil && existing.window === window) {
            entries.removeValue(forKey: key)
        }
    }

    func existingWindow(for key: String, excluding window: NSWindow?) -> NSWindow? {
        pruneDead()
        guard let candidate = entries[key]?.window, candidate !== window, candidate.isVisible else {
            return nil
        }
        return candidate
    }

    private func pruneDead() {
        entries = entries.filter { $0.value.window != nil }
    }
}

@MainActor
private final class MacShellOwningWindowBox {
    weak var window: NSWindow?
}

private struct MacShellWindowAccessor: NSViewRepresentable {
    let box: MacShellOwningWindowBox
    var onWindowAttached: () -> Void = {}

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            box.window = window
            onWindowAttached()
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window, box.window !== window {
            DispatchQueue.main.async {
                box.window = window
                onWindowAttached()
            }
        }
    }
}
