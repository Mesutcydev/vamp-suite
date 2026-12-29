import SwiftUI
import SharedModels
import SharedUI

/// Vamp Stream — a focused iPhone streaming client. Both Vamp Sync and Vamp Assistant Macs open
/// the app/window browser; whole-desktop control is Vamp Control's job.
@main
struct VampStreamApp: App {
    @UIApplicationDelegateAdaptor(VampStreamAppDelegate.self) private var appDelegate
    @StateObject private var environment: ClientAppEnvironment
    @StateObject private var appStream: AppStreamViewModel
    @StateObject private var vampAssistant: BeetCodeRemoteSessionViewModel
    @StateObject private var ageGate = DeclaredAgeRangeGateModel()
    @State private var launchSplash = VampStreamSplashLifecycle(
        previewsFullSequence: VampStreamSplashPreviewConfiguration.isEnabled
    )
    @AppStorage(VampStreamAppearance.key) private var appearance = VampStreamAppearance.dark
    @AppStorage(VampStreamAppearance.backgroundArtKey) private var showsBackgroundArt = true

    init() {
        VampStreamStreamingQualityPolicy.migrateAssistantResolution()
        let env = ClientAppEnvironment.makeDefault(clientName: "\(VampProductIdentity.streamName)")
        switch UserDefaults.standard.string(forKey: "vampstream.qualityMode") {
        case "performance": env.preferredQualityPreset = .performance
        case "quality": env.preferredQualityPreset = env.isUltraQualityEntitled ? .ultra : .quality
        case "auto": env.preferredQualityPreset = .balanced
        default:
            env.preferredQualityPreset = VampStreamStreamingQualityPolicy.preferredPreset(
                current: env.preferredQualityPreset, supportsUltra: env.isUltraQualityEntitled)
        }
        _environment = StateObject(wrappedValue: env)
        _appStream = StateObject(wrappedValue: AppStreamViewModel(environment: env))
        _vampAssistant = StateObject(wrappedValue: BeetCodeRemoteSessionViewModel())
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if let route = StreamDesignPreview.route {
                    StreamDesignPreview(route: route)
                } else {
                    VampStreamRootView(environment: environment, appStream: appStream, vampAssistant: vampAssistant)
                        .vampStreamAnimatedSplash(lifecycle: launchSplash)
                }
                #else
                VampStreamRootView(environment: environment, appStream: appStream, vampAssistant: vampAssistant)
                    .vampStreamAnimatedSplash(lifecycle: launchSplash)
                #endif
            }
                .preferredColorScheme(appearance.colorScheme)
                .environment(\.prSolidSurfaces, !showsBackgroundArt)
                .environment(\.prGlassBacking, showsBackgroundArt ? StreamReading.surface : nil)
                .environment(\.streamDesign, true)
                .tint(StreamDesign.accent)
                .onAppear { StreamAppIcon.synchronizeBrandMark() }
                .vampDeclaredAgeRangeGate(
                    model: ageGate,
                    appName: VampProductIdentity.streamName,
                    isReady: launchSplash.phase == .finished,
                    onBlocked: {
                        await environment.sessionCoordinator.disconnect()
                        vampAssistant.disconnect()
                    }
                )
        }
    }
}

/// Focused root state machine. There is no tab bar: the app is either choosing a saved Mac,
/// connecting, or selecting and streaming one of its app windows.
///
/// There is deliberately no whole-display destination here. Vamp Stream is the app-window
/// client; controlling an entire Mac desktop is Vamp Control's job. The Assistant surface
/// still falls back to `BeetCodeRemoteView` for the locked/permission states, but a paired
/// Mac always lands in the app browser.
struct VampStreamRootView: View {
    let environment: ClientAppEnvironment
    @ObservedObject var appStream: AppStreamViewModel
    @ObservedObject var vampAssistant: BeetCodeRemoteSessionViewModel
    @ObservedObject private var sessionCoordinator: ClientSessionCoordinator
    @StateObject private var pictureInPicture = RemotePictureInPictureController()
    @State private var pipQualityTask: Task<Void, Never>?
    @State private var connectingName: String?
    @State private var lastSyncHost: DiscoveredHostRow?
    @State private var lastAssistant: BeetCodeRemoteSessionViewModel.SavedAssistant?
    @State private var forgetChoice: BeetCodeRemoteSessionViewModel.SavedAssistant?
    @State private var assistantTask: Task<Void, Never>?
    @State private var syncTask: Task<Void, Never>?
    @State private var showVampAssistantPairing = false
    @State private var scannedAssistantEndpoint: BeetCodeRemoteEndpoint?
    @State private var showVampHostScanner = false
    @State private var hostScannerError: String?
    /// A scanned Mac waits here until the camera sheet has gone, then for the user's go-ahead.
    @State private var pendingScannedHost: DiscoveredHostRow?
    @State private var scannedHostToConfirm: DiscoveredHostRow?
    @AppStorage(VampStreamForgottenHosts.key) private var forgottenHostsRaw = ""
    @AppStorage(VampStreamHostSourceStore.key) private var hostSourceRaw = ""

    init(
        environment: ClientAppEnvironment,
        appStream: AppStreamViewModel,
        vampAssistant: BeetCodeRemoteSessionViewModel
    ) {
        self.environment = environment
        self.appStream = appStream
        self.vampAssistant = vampAssistant
        self.sessionCoordinator = environment.sessionCoordinator
    }

    static func shouldPresentSession(sessionID: UUID?, phase: ClientSessionCoordinator.SessionPhase) -> Bool {
        // The coordinator allocates an ID before negotiation. A failed attempt
        // can still have that ID, so it must not hide the connection error.
        sessionID != nil && phase != .error && phase != .idle
    }

    private var isConnected: Bool {
        Self.shouldPresentSession(sessionID: sessionCoordinator.activeSessionID, phase: sessionCoordinator.phase)
    }
    private var isConnecting: Bool {
        connectingName != nil && !isConnected && sessionCoordinator.phase != .error
    }
    private var isStreamingApp: Bool {
        if case .streaming = appStream.status { return true }
        return false
    }

    var body: some View {
        ZStack {
            VampStreamAppBackground()
            content
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChangeCompat(of: isConnected) { connected in
            if connected { connectingName = nil }
        }
        .onChangeCompat(of: sessionCoordinator.phase) { phase in
            if phase == .error || phase == .idle {
                connectingName = nil
                pipQualityTask?.cancel()
                pipQualityTask = nil
                pictureInPicture.stop()
            }
        }
        .task {
            environment.pictureInPictureStateProvider = { [weak pictureInPicture = pictureInPicture] in
                guard let pictureInPicture else { return (false, false, false) }
                return (pictureInPicture.isActive, pictureInPicture.isStarting, pictureInPicture.canAutoStartNow)
            }
            pictureInPicture.onDidStart = {
                pipQualityTask?.cancel()
                pipQualityTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(2500))
                    guard !Task.isCancelled, pictureInPicture.isActive else { return }
                    sessionCoordinator.setTemporaryQualityOverride(.performance, reason: "pip_active")
                }
            }
            pictureInPicture.onDidStop = {
                pipQualityTask?.cancel()
                pipQualityTask = nil
                sessionCoordinator.setTemporaryQualityOverride(nil, reason: "pip_stopped")
                environment.handlePictureInPictureDidStop()
            }
        }
        .onChangeCompat(of: vampAssistant.session?.address) { address in
            // A Companion scanned from the Sync card must remain visible after
            // disconnecting. Change the host filter only after pairing succeeds.
            if address != nil, hostSourceRaw == VampStreamHostSource.sync.rawValue {
                hostSourceRaw = VampStreamHostSource.both.rawValue
            }
        }
        .onChangeCompat(of: sessionCoordinator.connectedHostFingerprint) { fingerprint in
            // A QR or typed address starts as an anonymous row; the Mac's real identity only
            // arrives with the handshake. Connecting is the user asking for this Mac, so a Mac
            // they once forgot comes back under every identity it is known by.
            guard let fingerprint = fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !fingerprint.isEmpty else { return }
            var ids: Set<String> = [fingerprint]
            for row in environment.sharedHostsViewModel.hosts where row.forgetIdentities.contains(fingerprint) {
                ids.formUnion(row.forgetIdentities)
            }
            forgottenHostsRaw = VampStreamForgottenHosts.restoring(ids, in: forgottenHostsRaw)
        }
        .fullScreenCover(isPresented: $showVampAssistantPairing, onDismiss: {
            scannedAssistantEndpoint = nil
        }) {
            BeetCodePairingView(model: vampAssistant, initialEndpoint: scannedAssistantEndpoint)
        }
        .sheet(isPresented: $showVampHostScanner, onDismiss: {
            // Present only after the camera sheet finishes dismissing.
            if scannedAssistantEndpoint != nil { showVampAssistantPairing = true }
            if let host = pendingScannedHost {
                pendingScannedHost = nil
                scannedHostToConfirm = host
            }
        }) {
            NavigationStack {
                BeetCodeQRScannerView(source: .mac, onPayload: handleVampHostPayload)
                    .navigationTitle("Scan Mac QR code")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showVampHostScanner = false }
                        }
                    }
            }
            .presentationDetents([.large])
        }
        .confirmationDialog(
            "Forget \(forgetChoice?.displayName ?? "this Mac")?",
            isPresented: Binding(get: { forgetChoice != nil }, set: { if !$0 { forgetChoice = nil } }),
            titleVisibility: .visible
        ) {
            Button("Forget Mac", role: .destructive) {
                if let saved = forgetChoice {
                    vampAssistant.forget(saved)
                    if lastAssistant?.id == saved.id { lastAssistant = nil }
                }
                forgetChoice = nil
            }
            Button("Cancel", role: .cancel) { forgetChoice = nil }
        } message: {
            Text("This removes the saved connection from this device. You will need to pair with this Mac again.")
        }
        .confirmationDialog(
            "Connect to \(scannedHostToConfirm?.title ?? "this Mac")?",
            isPresented: Binding(get: { scannedHostToConfirm != nil }, set: { if !$0 { scannedHostToConfirm = nil } }),
            titleVisibility: .visible
        ) {
            Button("Connect") {
                if let host = scannedHostToConfirm { connect(to: host) }
                scannedHostToConfirm = nil
            }
            Button("Cancel", role: .cancel) { scannedHostToConfirm = nil }
        } message: {
            Text("\(scannedHostToConfirm?.subtitle ?? ""). Only continue if this code was shown on your own Mac's screen: a code from anywhere else can point you to someone else's computer.")
        }
        .alert("QR code not recognised", isPresented: Binding(
            get: { hostScannerError != nil },
            set: { if !$0 { hostScannerError = nil } }
        )) {
            Button("OK", role: .cancel) { hostScannerError = nil }
        } message: {
            Text(hostScannerError ?? "Scan a pairing QR code shown by Sync, Assistant, or Companion on your Mac.")
        }
    }

    @ViewBuilder private var content: some View {
        if let session = vampAssistant.session {
            VampAssistantAppStreamView(
                session: session,
                onClose: { vampAssistant.disconnect() },
                onRefreshStatus: { await vampAssistant.refreshStatus() }
            )
        } else if vampAssistant.isPairing && !showVampAssistantPairing {
            VampStreamConnectingView(name: lastAssistant?.displayName ?? "Mac", detail: "Checking your saved connection and loading apps.") {
                assistantTask?.cancel()
                vampAssistant.cancelConnectionAttempt()
            }
        } else if isConnected {
            if let caps = sessionCoordinator.negotiatedCapabilities {
                if caps.supportsAppStreaming {
                    AppStreamBrowserView(
                        environment: environment,
                        vm: appStream,
                        pictureInPicture: pictureInPicture
                    ) {
                        pipQualityTask?.cancel()
                        pipQualityTask = nil
                        pictureInPicture.detach()
                        appStream.forgetSelection()
                        Task { await sessionCoordinator.disconnect() }
                    }
                } else {
                    VampStreamMessageView(
                        icon: "macwindow.badge.plus",
                        title: "App Streaming Unavailable",
                        message: "This Mac's \(VampProductIdentity.syncName) doesn't support App Streaming yet. It needs to be updated (macOS 14 or newer).",
                        actionTitle: "Disconnect"
                    ) { Task { await sessionCoordinator.disconnect() } }
                }
            } else {
                // Connected, but capabilities aren't negotiated yet — keep waiting, don't
                // misreport as unsupported.
                VampStreamConnectingView(name: sessionCoordinator.connectedHostName ?? connectingName ?? "Mac", detail: connectionDetail, fingerprint: approvalFingerprint,
                                         hostConfirmation: sessionCoordinator.pendingHostConfirmation,
                                         usesOlderSync: sessionCoordinator.hostUsesLegacyHandshake,
                                         onConfirmHost: sessionCoordinator.confirmPendingHost) {
                    syncTask?.cancel()
                    Task { await sessionCoordinator.disconnect() }
                }
            }
        } else if isConnecting {
            VampStreamConnectingView(name: connectingName ?? "Mac", detail: connectionDetail, fingerprint: approvalFingerprint,
                                     hostConfirmation: sessionCoordinator.pendingHostConfirmation,
                                     usesOlderSync: sessionCoordinator.hostUsesLegacyHandshake,
                                     onConfirmHost: sessionCoordinator.confirmPendingHost) {
                syncTask?.cancel()
                connectingName = nil
                Task { await sessionCoordinator.disconnect() }
            }
        } else {
            VampStreamConnectView(
                environment: environment,
                onConnect: { host in connect(to: host) },
                onPairVampAssistant: {
                    scannedAssistantEndpoint = nil
                    showVampAssistantPairing = true
                },
                onScanVampHost: { showVampHostScanner = true },
                pairedVampAssistants: vampAssistant.savedAssistants,
                vampAssistantAvailability: vampAssistant.availabilityByAddress,
                // Keep the two providers' failures separate. Merging the coordinator's message
                // into the Assistant slot is what labelled a Vamp Sync failure as an Assistant one.
                vampAssistantError: vampAssistant.lastError,
                vampSyncError: sessionCoordinator.errorMessage,
                // The host-busy rejection is per-host: `connectedHostName` survives that path, so
                // it names exactly which Mac refused and only that row shows "In use".
                busyHostName: VampStreamHostBusy.isHostBusy(sessionCoordinator.errorMessage)
                    ? sessionCoordinator.connectedHostName
                    : nil,
                onAppStream: { saved in reconnectAssistant(saved) },
                onForgetVampAssistant: { saved in forgetChoice = saved },
                onRetrySync: lastSyncHost.map { host in { connect(to: host) } },
                onRetryAssistant: lastAssistant.map { saved in { reconnectAssistant(saved) } }
            )
            .task(id: vampAssistant.savedAssistants) {
                await vampAssistant.refreshAvailability()
            }
        }
    }

    private func handleVampHostPayload(_ payload: String) {
        switch VampStreamPairingScan.parse(payload) {
        case .assistant(let endpoint):
            hostScannerError = nil
            scannedAssistantEndpoint = endpoint
            showVampHostScanner = false
        case .sync(let address, let fingerprint):
            guard let host = environment.sharedHostsViewModel.addManualHost(address: address, scannedFingerprint: fingerprint) else {
                rejectScannedPayload()
                return
            }
            if hostSourceRaw == VampStreamHostSource.assistant.rawValue {
                hostSourceRaw = VampStreamHostSource.both.rawValue
            }
            hostScannerError = nil
            // A scanned address and key are trusted, so ask before connecting rather than
            // letting any printed or posted code send the app straight to a host.
            pendingScannedHost = host
            showVampHostScanner = false
        case nil:
            rejectScannedPayload()
        }
    }

    private func rejectScannedPayload() {
        scannedAssistantEndpoint = nil
        hostScannerError = String(localized: "Scan a pairing QR code shown by Sync, Assistant, or Companion on your Mac, then try again.")
        showVampHostScanner = false
    }

    private func reconnectAssistant(_ saved: BeetCodeRemoteSessionViewModel.SavedAssistant) {
        lastAssistant = saved
        assistantTask?.cancel()
        assistantTask = Task { await vampAssistant.reconnect(saved) }
    }

    /// Only while the Mac can be holding an approval prompt; earlier it would be noise.
    private var approvalFingerprint: String? {
        switch sessionCoordinator.phase {
        case .signalingConnected, .negotiating: return environment.clientIdentity.publicKeyFingerprint
        default: return nil
        }
    }

    private var connectionDetail: String {
        switch sessionCoordinator.phase {
        case .idle, .connecting: return "Contacting your Mac. Keep \(VampProductIdentity.syncName) open and stay on the same private network."
        case .signalingConnected: return "Mac reached. Preparing the secure connection."
        case .negotiating: return "If \(VampProductIdentity.syncName) asks to approve this device, check that the fingerprint below matches, then approve it on your Mac."
        case .waitingForMedia, .receiving: return "Connected. Loading apps from your Mac."
        case .error: return "The connection could not be completed. Return to your Macs to try again."
        }
    }

    private func connect(to host: DiscoveredHostRow) {
        forgottenHostsRaw = VampStreamForgottenHosts.restoring(host.forgetIdentities, in: forgottenHostsRaw)
        lastSyncHost = host
        connectingName = host.title
        syncTask?.cancel()
        environment.sharedHostsViewModel.connect(to: host)
        syncTask = Task {
            if sessionCoordinator.activeSessionID != nil { await sessionCoordinator.disconnect() }
            guard !Task.isCancelled else { return }
            await sessionCoordinator.connect(
                to: host.endpoint,
                qualityPreset: environment.effectivePreferredQualityPreset
            )
        }
    }
}

struct VampStreamAppBackground: View {
    var body: some View {
        VampStreamEnvironmentBackdrop()
    }
}
