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
        .onChange(of: screenSharing.activeHost?.id) { id in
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
            applyInitialTargetIfNeeded()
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
            let password = screenSharing.library.savedPassword(for: saved.id) ?? ""
            if !password.isEmpty || saved.authMode == .none {
                screenSharing.connect(host: saved, password: password)
            }
            return
        }
        guard target.kind == .syncSession, let hostID = target.hostID else { return }
        Task {
            await environment.sharedHostsViewModel.start()
            if let row = environment.sharedHostsViewModel.displayHosts.first(where: { $0.endpoint.metadata.hostID == hostID }) {
                let prefs = MacConnectionPreferenceStore().load(for: MacHostNicknameStore.key(for: row.endpoint))
                let preset = prefs.resolvedQualityPreset(
                    fallback: environment.effectivePreferredQualityPreset,
                    supportsUltra: environment.isUltraQualityEntitled
                )
                await coordinator.connect(to: row.endpoint, qualityPreset: preset)
            }
        }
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
