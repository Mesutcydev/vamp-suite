import AppKit
import CoreImage
import Diagnostics
import SwiftUI
import SharedModels
import SharedProtocol
import SharedUtilities
import TransportWebRTC
import UniformTypeIdentifiers

/// The active streaming screen: remote video with full keyboard/mouse control,
/// a control bar (display switching, clipboard sync, audio mute, stats) and the
/// same renderer/session wiring the iOS RemoteDesktopView performs.
struct MacRemoteSessionView: View {
    @ObservedObject var environment: ClientAppEnvironment
    @ObservedObject private var coordinator: ClientSessionCoordinator
    @ObservedObject private var displayLayoutVM: DisplayLayoutViewModel
    /// Owned by `MacShellView` so it outlives a transient `.error` phase.
    @ObservedObject private var reconnectCoordinator: ClientReconnectCoordinator
    @Binding private var floatsOnTop: Bool

    @StateObject private var rendererVM: VideoRendererViewModel
    @StateObject private var multiDisplay: MultiDisplayRenderer
    @State private var multiActive = false
    @State private var browsingApps = false
    @State private var appStreamBlocked = false
    @State private var desktopDisplays: [DisplayDescriptor] = []
    @State private var pendingDesktopID: String?
    @StateObject private var inputController: MacRemoteInputController
    @StateObject private var statsVM: SessionStatsViewModel
    @StateObject private var audioRenderer = ClientAudioRenderer()
    @StateObject private var clipboardSync = ClientClipboardSyncManager()
    @StateObject private var fileTransferManager: ClientFileTransferManager
    @StateObject private var terminalWorkspace = MacTerminalWorkspaceModel()
    /// Drives the app browser for hosts that stream a single window (Vamp Sync).
    @StateObject private var appStream: AppStreamViewModel
    @ObservedObject private var nicknames = MacHostNicknameStore.shared

    private let initialDisplayID: String?
    @State private var didApplyInitialDisplayID = false
    @State private var displaySwitchObserverTask: Task<Void, Never>?
    @State private var isTerminalPresented = false
    @State private var clipboardAckContinuation: CheckedContinuation<Bool, Never>?
    @State private var clipboardAckTimeoutTask: Task<Void, Never>?
    @State private var pendingSendURLs: [URL] = []
    /// Local View-Only markup annotations (never transmitted to the host).
    @State private var isMarkupEnabled = false
    @State private var markupStrokes: [MacLocalMarkupStroke] = []
    @State private var markupColor: Color = .red
    /// Client-side laser pointer: a local-only glowing dot/trail over the stream.
    @State private var isLaserPointerEnabled = false
    /// Floating read-only Picture-in-Picture panel mirroring the active stream.
    @StateObject private var pictureInPicture = MacPictureInPictureController()
    /// Re-fits the Actual Size window when it moves between screens of different
    /// backing scale (Retina → non-Retina), so 1:1 stays 1:1.
    @State private var screenChangeObserver: NSObjectProtocol?
    /// Actual Size is a persisted per-host preference: on a session that STARTS
    /// in 1:1 the window was never resized to the picture (the refit used to run
    /// only when the user *entered* the mode), leaving a 1:1 picture floating in
    /// a bigger window. Fit the window exactly once per session, at the first
    /// frame, so 1:1 always opens wrapped around the picture.
    @State private var didAutoFitActualSize = false

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    /// Transient confirmation toast (e.g. after saving a screenshot).
    @State private var sessionToast: String?
    @State private var sessionToastIsError = false
    @State private var sessionToastTask: Task<Void, Never>?
    @State private var confirmsForgetUnlockPassword = false

    /// Remote login-screen unlock: when the host reports it's locked, the client
    /// shows a password field and sends it over the control channel (the host
    /// types it into the login window). Mirrors the iOS client's unlock overlay.
    @State private var unlockPasswordText = ""
    @State private var isUnlockSubmitting = false
    /// The host never reports an unlock result, so a wrong password looked like nothing
    /// happened. Set when the Mac is still locked after the attempt window.
    @State private var unlockDidNotTake = false
    @State private var rememberUnlockPassword = true
    @State private var unlockAuthError: String?
    @State private var showsManualUnlockField = false
    @State private var didAutoPromptBiometricUnlock = false
    @State private var hasSavedUnlockPassword = false
    @State private var unlockWatchdogTask: Task<Void, Never>?
    @State private var isFileDropTargeted = false
    @State private var fileTransferAutoDismissTask: Task<Void, Never>?
    @FocusState private var unlockPasswordFieldFocused: Bool
    @State private var showScreenAI = false
    @State private var keyboardFocused = false
    /// Prevents App Nap and idle display sleep while actively viewing a live Mac session.
    @State private var sessionActivity: NSObjectProtocol?
    @State private var isCompactToolbar = true
    @State private var showsConnectionDetails = false
    @State private var showsKeyboardHelp = false
    @State private var showsQualitySettings = false

    @AppStorage("client.clipboard.enabled") private var clipboardEnabled = true
    @AppStorage(ClientFileTransferPreference.storageKey) private var fileTransferEnabled = true
    @State private var preferences = MacConnectionPreferences()
    @State private var loadedPreferenceKey: String?
    private var displayMode: DisplayMappingEngine.DisplayMode {
        DisplayMappingEngine.DisplayMode(rawValue: preferences.displayModeRaw) ?? .fitDisplay
    }

    init(
        environment: ClientAppEnvironment,
        reconnectCoordinator: ClientReconnectCoordinator,
        floatsOnTop: Binding<Bool> = .constant(false),
        initialDisplayID: String? = nil
    ) {
        self.environment = environment
        self.coordinator = environment.sessionCoordinator
        self.displayLayoutVM = environment.displayLayoutViewModel
        self.reconnectCoordinator = reconnectCoordinator
        self._floatsOnTop = floatsOnTop
        self.initialDisplayID = initialDisplayID
        let renderer = VideoRendererViewModel(webRTCSessionManager: environment.webRTCSessionManager)
        _rendererVM = StateObject(wrappedValue: renderer)
        _multiDisplay = StateObject(wrappedValue: MultiDisplayRenderer(
            webRTCSessionManager: environment.webRTCSessionManager, primary: renderer
        ))
        _inputController = StateObject(wrappedValue: MacRemoteInputController(
            sessionManager: environment.webRTCSessionManager
        ))
        _statsVM = StateObject(wrappedValue: SessionStatsViewModel(
            webRTCSessionManager: environment.webRTCSessionManager,
            sessionCoordinator: environment.sessionCoordinator
        ))
        _fileTransferManager = StateObject(wrappedValue: ClientFileTransferManager(
            webRTCSessionManager: environment.webRTCSessionManager,
            sessionCoordinator: environment.sessionCoordinator,
            clientIdentity: environment.clientIdentity
        ))
        _appStream = StateObject(wrappedValue: AppStreamViewModel(environment: environment))
    }

    /// Honours a local rename for the whole session, not just the host list.
    private var hostDisplayName: String {
        if let endpoint = coordinator.lastEndpoint {
            return nicknames.displayName(for: endpoint)
        }
        return coordinator.connectedHostName ?? "Connected"
    }

    // MARK: - App streaming (Vamp Sync)

    /// True when the host negotiated App Streaming but has no display stream to
    /// offer — Vamp Sync. Such a host starts no capture at all until the client
    /// names a window, so the session must present the app browser instead of
    /// waiting for video that is never coming.
    private var isAppStreamingOnlyHost: Bool {
        coordinator.appStreamingOnlySession
    }

    /// The browser replaces the video surface until the host confirms a target.
    private var showsAppBrowser: Bool {
        guard isAppStreamingOnlyHost || browsingApps else { return false }
        if case .streaming = appStream.status { return false }
        return true
    }

    private var preferenceKey: String? { coordinator.lastEndpoint.map { MacHostNicknameStore.key(for: $0) } }

    private func loadPreferences() {
        guard let key = preferenceKey, key != loadedPreferenceKey else { return }
        preferences = MacConnectionPreferenceStore().load(for: key)
        loadedPreferenceKey = key
    }

    private var effectiveViewOnly: Bool {
        preferences.resolvedViewOnly(fallback: environment.prefersViewOnly)
    }

    private var effectiveClipboardEnabled: Bool {
        preferences.resolvedClipboardEnabled(fallback: clipboardEnabled)
    }

    private var effectiveQualityPreset: StreamQualityPreset {
        preferences.resolvedQualityPreset(
            fallback: coordinator.activeQualityPreset,
            supportsUltra: environment.isUltraQualityEntitled
        )
    }

    private var viewOnlyBinding: Binding<Bool> {
        Binding(
            get: { effectiveViewOnly },
            set: { newValue in
                guard MacDistributionPolicy.allowsRemoteChanges else { return }
                preferences.prefersViewOnly = newValue
                environment.prefersViewOnly = newValue
            }
        )
    }

    /// Data channel readiness is independent of video stall or View Only so
    /// Terminal, File Transfer, and Fetch Clipboard keep working.
    private var dataChannelReady: Bool {
        coordinator.activeSessionID != nil
            && (coordinator.phase == .receiving || coordinator.phase == .waitingForMedia)
            && !reconnectCoordinator.isReconnecting
            && !coordinator.isReconnectInProgress
    }

    private var inputReadiness: MacInputReadiness {
        .resolve(connected: dataChannelReady,
                 locked: coordinator.hostLockState == .lockedOrLoginWindow,
                 choosingApp: showsAppBrowser,
                 receivingVideo: activeVideoRenderer.hasDecodedFrame && !displayLayoutVM.isSwitchingDisplay,
                 viewOnly: effectiveViewOnly || isMarkupEnabled)
    }

    private var activeVideoRenderer: VideoRendererViewModel {
        (multiActive && appStream.streamedWindow == nil) ? (multiDisplay.focusedRenderer ?? rendererVM) : rendererVM
    }

    /// The stream surface and its in-window overlays, split from `body` so the
    /// compiler type-checks the visual tree and the modifier chain separately.
    private var sessionSurface: some View {
        ZStack(alignment: .top) {
            MacVideoStreamView(
                renderer: activeVideoRenderer,
                input: inputController,
                isInputEnabled: inputReadiness.canSendInput,
                usesLocalCursor: coordinator.negotiatedCapabilities?.supportsCursorlessCapture == true,
                remoteCursorShape: coordinator.remoteCursorShape,
                displayMode: displayMode,
                onKeyboardFocusChange: { keyboardFocused = $0 },
                keepsDisplayShortcutsLocal: preferences.keepsDisplayShortcutsLocal,
                systemShortcutCaptureEnabled: preferences.systemShortcutCaptureEnabled,
                laserPointerEnabled: isLaserPointerEnabled,
                onSystemShortcutCaptureDisengaged: {
                    preferences.systemShortcutCaptureEnabled = false
                    showSessionToast("System shortcut capture turned off", isError: false)
                }
            )
            .ignoresSafeArea()

            if isMarkupEnabled && !showsAppBrowser {
                MacLocalMarkupOverlay(
                    strokes: $markupStrokes,
                    strokeColor: $markupColor,
                    onDone: { isMarkupEnabled = false }
                )
            }

            // Two distinct loss paths must both surface the overlay:
            // 1. transport-level .disconnected/.failed → reconnectCoordinator.isReconnecting
            // 2. half-open connection (host sleep, AP roam with TCP kept alive) — the
            //    transport still reports .connected, only the pong-liveness watchdog
            //    notices and flips coordinator.phase to .error while it auto-retries.
            //    Without this branch the view kept showing the last frozen frame with
            //    no feedback and the app looked hung until the user force-quit it.
            if reconnectCoordinator.isReconnecting || coordinator.phase == .error {
                reconnectOverlay
            } else if showsAppBrowser {
                MacAppStreamPicker(
                    vm: appStream,
                    hostName: hostDisplayName,
                    onDisconnect: { Task { await coordinator.endSession() } }
                )
            } else if !activeVideoRenderer.hasDecodedFrame {
                waitingForVideoOverlay
            }

            if !showsAppBrowser && !reconnectCoordinator.isReconnecting && coordinator.phase != .error {
                VStack(spacing: 8) {
                    if displayLayoutVM.isSwitchingDisplay && activeVideoRenderer.hasDecodedFrame {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Switching display…")
                                .font(.callout)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                        .allowsHitTesting(false)
                    } else {
                        MacKeyboardFocusHint(readiness: inputReadiness, keyboardFocused: keyboardFocused)
                    }

                    if let warning = displayLayoutVM.mappingWarningMessage, appStream.streamedWindow == nil {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .macGlassSurface(in: Capsule())
                    }
                    if let transfer = fileTransferManager.activeTransfer {
                        fileTransferPanel(transfer)
                    }
                    if multiActive && appStream.streamedWindow == nil {
                        MultiDisplayThumbnailStrip(multi: multiDisplay, onFocus: focusDisplay)
                    }
                }
                .padding(.top, 10)
                .padding(.horizontal, 12)
            }
        }
        .background(Color.black)
        // Tell an app-streaming host the shape of the surface it is streaming
        // into, so it fits the window to this window instead of guessing.
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { appStream.updateClientViewport(size: proxy.size) }
                    .onChange(of: proxy.size) { appStream.updateClientViewport(size: $0) }
            }
        }
        .modifier(MacSessionWidthReader(isCompact: $isCompactToolbar))
    }

    var body: some View {
        sessionSurface
        .toolbar { sessionWindowToolbar.compactSessionChrome() }
        .focusedSceneValue(\.remoteDisplayMode, $preferences.displayModeRaw)
        .focusedSceneValue(\.keepsDisplayShortcutsLocal, preferences.keepsDisplayShortcutsLocal)
        .focusedSceneValue(\.cycleRemoteDisplay, cycleRemoteDisplayHandler)
        .focusedSceneValue(\.sessionActions, MacSessionFocusedActions(
            canScreenshot: activeVideoRenderer.hasDecodedFrame,
            canOpenTerminal: dataChannelReady
                && coordinator.negotiatedCapabilities?.supportsTerminal == true
                && MacDistributionPolicy.allowsRemoteChanges,
            canChooseApp: coordinator.negotiatedCapabilities?.supportsAppStreaming == true
                && !displayLayoutVM.isSwitchingDisplay,
            canSendCommandTab: inputReadiness.canSendInput,
            captureScreenshot: captureScreenshot,
            openTerminal: { isTerminalPresented = true },
            chooseApp: browseApps,
            sendCommandTab: {
                guard inputReadiness.canSendInput else { return }
                inputController.keyPress(
                    keyCode: MacRemoteShortcut.commandTab.keyCode,
                    modifiers: MacRemoteShortcut.commandTab.modifiers
                )
            }
        ))
        .onAppear(perform: loadPreferences)
        .onChange(of: preferences.displayModeRaw) { raw in
            if raw == DisplayMappingEngine.DisplayMode.actualSize.rawValue { resizeWindowToActualSize() }
        }
        .onChange(of: preferenceKey) { _ in loadPreferences() }
        .onChange(of: preferences) { value in
            guard let key = loadedPreferenceKey, key == preferenceKey else { return }
            MacConnectionPreferenceStore().save(value, for: key)
        }
        .sheet(isPresented: $showsQualitySettings) {
            MacSessionQualitySettings(
                selection: Binding(
                    get: { effectiveQualityPreset },
                    set: { preset in
                        guard coordinator.phase == .receiving else { return }
                        let sanitized = MacStreamingQualityPolicy.sanitizedPreset(
                            preset,
                            supportsUltra: environment.isUltraQualityEntitled
                        )
                        preferences.preferredQualityPreset = sanitized
                        environment.preferredQualityPreset = sanitized
                        coordinator.setPreferredQuality(sanitized)
                    }
                ),
                supportsUltra: environment.isUltraQualityEntitled,
                isConnected: coordinator.phase == .receiving,
                streamDescription: liveStreamDescription,
                supportsTextSharpness: coordinator.negotiatedCapabilities?.supportsTextSharpness == true,
                textSharpnessEnabled: Binding(
                    get: { preferences.textSharpnessEnabled },
                    set: { enabled in
                        preferences.textSharpnessEnabled = enabled
                        if coordinator.phase == .receiving {
                            coordinator.setPreferredTextSharpness(enabled)
                        }
                    }
                ),
                supportsVirtualDisplayProfiles: coordinator.negotiatedCapabilities?.supportsVirtualDisplayProfiles == true,
                selectedVirtualDisplayPreset: $preferences.virtualDisplayPreset,
                onApplyVirtualDisplayPreset: sendVirtualDisplayProfileRequest
            )
        }
        .sheet(isPresented: $showsKeyboardHelp) {
            MacKeyboardHelp(
                keepsDisplayShortcutsLocal: $preferences.keepsDisplayShortcutsLocal,
                systemShortcutCaptureEnabled: $preferences.systemShortcutCaptureEnabled
            )
        }
        .overlay(alignment: .bottomLeading) {
            if environment.showsStatsOverlay && !showsAppBrowser {
                SessionToolbarLiveStats(framesPerSecond: statsVM.metrics.framesPerSecond,
                    latencyMs: statsVM.metrics.latencyMs, bitrateKbps: statsVM.metrics.bitrateKbps)
                    .padding(12).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if let sessionToast {
                sessionToastView(sessionToast, isError: sessionToastIsError)
                    .padding(.bottom, 28)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay {
            if isFileDropTargeted && fileTransferEnabled && MacDistributionPolicy.allowsRemoteChanges && dataChannelReady {
                ZStack {
                    Color.black.opacity(0.55).ignoresSafeArea()
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.up.doc.fill")
                            .font(.system(size: 38, weight: .light))
                            .foregroundStyle(Color.accentColor)
                        Text("Drop files to send to \(coordinator.connectedHostName ?? "Mac")")
                            .font(.headline)
                            .foregroundStyle(.white)
                    }
                    .padding(28)
                    .macGlassSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous), isInteractive: false)
                    .overlay {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard fileTransferEnabled,
                  MacDistributionPolicy.allowsRemoteChanges,
                  dataChannelReady,
                  !urls.isEmpty else { return false }
            enqueueFilesToSend(urls)
            return true
        } isTargeted: { targeted in
            isFileDropTargeted = targeted
        }
        .overlay {
            if coordinator.hostLockState == .lockedOrLoginWindow {
                hostLockedOverlay
            }
        }
        .onAppear(perform: startSession)
        .alert("App windows need your local network", isPresented: $appStreamBlocked) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("In the App Store edition, app windows are shared only over Wi-Fi or Ethernet. Connect to this Mac on your local network to view them.")
        }
        .task(id: rendererVM.isReceiving) {
            // Keeps this Mac's card thumbnail close to the screen as the session ends.
            while rendererVM.isReceiving, !Task.isCancelled {
                recordThumbnail()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onDisappear {
            fileTransferAutoDismissTask?.cancel()
            fileTransferAutoDismissTask = nil
            unlockWatchdogTask?.cancel()
            unlockWatchdogTask = nil
            clipboardAckTimeoutTask?.cancel()
            clipboardAckTimeoutTask = nil
            resolveClipboardAck(accepted: false)
            pendingSendURLs.removeAll()
            recordThumbnail()
            let connected = coordinator.phase == .receiving || coordinator.phase == .waitingForMedia
            exitMultiDisplay(notifyHost: connected)
            appStream.stop()
            stopSession()
        }
        .onChange(of: coordinator.isReconnectInProgress) { reconnecting in
            guard reconnecting else {
                resumeAppWindowIfNeeded()
                return
            }
            // A fresh host attachment starts with its negotiated source. Do not
            // keep a stale window coordinate map or secondary decoders over a newly captured desktop.
            appStream.stop()
            multiActive = false
            multiDisplay.stopAll()
            browsingApps = false
            pendingDesktopID = nil
            desktopDisplays = []
        }
        .onChange(of: coordinator.appStreamingOnlySession) { _ in
            startAppStreamingIfNeeded()
        }
        .onChange(of: coordinator.hostLockState) { lockState in
            if lockState == .unlockedActiveSession {
                unlockWatchdogTask?.cancel()
                unlockWatchdogTask = nil
                unlockPasswordText = ""
                isUnlockSubmitting = false
                unlockDidNotTake = false
                unlockAuthError = nil
                showsManualUnlockField = false
                didAutoPromptBiometricUnlock = false
                unlockPasswordFieldFocused = false
            }
            guard showsAppBrowser else { return }
            // A locked Mac rejects app inventory and launch commands outright,
            // so pause the bounded retries instead of burning them on refusals.
            if lockState == .lockedOrLoginWindow {
                appStream.pauseForHostLock()
            } else {
                appStream.resumeAfterHostUnlock()
            }
        }
        .onChange(of: coordinator.activeSessionID) { sessionID in
            inputController.sessionID = sessionID
            if let sessionID {
                recordReconnectState(sessionID: sessionID)
                clipboardSync.activate(sessionID: sessionID, send: { [weak coord = coordinator] envelope in
                    coord?.sendClipboardEnvelope(envelope)
                })
                terminalWorkspace.activate(sessionID: sessionID, send: { [weak coord = coordinator] envelope in
                    try coord?.sendTerminalEnvelope(envelope)
                })
            } else {
                // The session is over: the floating stream panel must not outlive it.
                pictureInPicture.close()
            }
        }
        .onChange(of: appStream.streamedWindow) { _ in refreshMapping() }
        .onChange(of: displayLayoutVM.layout) { _ in
            if appStream.streamedWindow == nil && !showsAppBrowser && !displayLayoutVM.displays.isEmpty {
                desktopDisplays = []
            }
            if !didApplyInitialDisplayID, let targetDisplayID = initialDisplayID,
               displayLayoutVM.displays.contains(where: { $0.id == targetDisplayID }),
               displayLayoutVM.selectedDisplayID != targetDisplayID {
                didApplyInitialDisplayID = true
                requestDesktop(to: targetDisplayID)
            }
            if multiActive {
                let displays = displayLayoutVM.displays
                if displays.count <= 1 {
                    exitMultiDisplay(notifyHost: true)
                } else {
                    let ordered = multiDisplayOrdered(from: displays)
                    multiDisplay.setActive(count: ordered.count, labels: multiDisplayLabels(for: ordered))
                }
            }
            refreshMapping()
        }
        .onChange(of: displayLayoutVM.selectedDisplayID) { _ in
            didAutoFitActualSize = false
            refreshMapping()
            if let sessionID = coordinator.activeSessionID {
                recordReconnectState(sessionID: sessionID)
            }
        }
        .onChange(of: displayLayoutVM.streamConfiguration) { _ in refreshMapping() }
        .onChange(of: displayLayoutVM.switchFailureReason) { reason in
            guard let reason, !reason.isEmpty else { return }
            showSessionToast(reason, isError: true)
            displayLayoutVM.clearSwitchFailure()
        }
        .onChange(of: rendererVM.frameSize) { frameSize in
            guard let frameSize else { return }
            if displayMode == .actualSize, !didAutoFitActualSize, rendererVM.isReceiving {
                didAutoFitActualSize = true
                resizeWindowToActualSize()
            }
            displayLayoutVM.noteFirstFrameAfterSwitch()
            if appStream.streamedWindow != nil || showsAppBrowser {
                refreshMapping()
                return
            }
            // Only reconcile primary's stream configuration when viewing wire 0; otherwise
            // secondary display dimensions would overwrite the primary display mapping.
            if !multiActive || multiDisplay.focusedWireID == 0 {
                if displayLayoutVM.reconcileStreamFrameSize(frameSize) {
                    coordinator.requestKeyframeRefresh(reason: "display mapping frame size mismatch")
                } else {
                    displayLayoutVM.noteMissingStreamConfigurationIfNeeded(frameSize: frameSize)
                }
            }
            refreshMapping()
        }
        .alert("Incoming File", isPresented: incomingFilePromptBinding, presenting: fileTransferManager.incomingPrompt) { _ in
            Button("Decline", role: .cancel) { fileTransferManager.rejectIncomingTransfer() }
            Button("Accept") { fileTransferManager.acceptIncomingTransfer() }
        } message: { prompt in
            Text("\(coordinator.connectedHostName ?? "Your Mac") wants to send “\(prompt.fileName)” (\(Self.byteString(prompt.fileSize))). Save it to this Mac?")
        }
        .onChange(of: fileTransferManager.isReceivedFileSavePresented) { presented in
            if presented { presentReceivedFileSave() }
        }
        .onChange(of: fileTransferManager.lastMessage) { message in
            guard let message, !message.isEmpty,
                  fileTransferManager.activeTransfer == nil,
                  fileTransferManager.incomingPrompt == nil else { return }
            showSessionToast(message, isError: true)
            fileTransferManager.acknowledgeLastMessage()
        }
        .onChange(of: fileTransferManager.activeTransfer?.status) { status in
            fileTransferAutoDismissTask?.cancel()
            fileTransferAutoDismissTask = nil
            switch status {
            case .completed, .canceled, .failed:
                if !pendingSendURLs.isEmpty, fileTransferManager.pendingReceivedFile == nil {
                    drainNextQueuedFile()
                    return
                }
            default:
                break
            }
            guard case .completed = status, fileTransferManager.pendingReceivedFile == nil else { return }
            fileTransferAutoDismissTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(3.5))
                guard !Task.isCancelled else { return }
                if fileTransferManager.pendingReceivedFile == nil,
                   case .completed = fileTransferManager.activeTransfer?.status {
                    withAnimation(MacBrand.motion(.easeOut(duration: 0.2))) {
                        fileTransferManager.dismissTransfer()
                    }
                }
            }
        }
        .sheet(isPresented: $isTerminalPresented) {
            MacTerminalScreen(workspace: terminalWorkspace)
        }
        .sheet(isPresented: $showScreenAI) {
            MacScreenAIView(
                frameProvider: { activeVideoRenderer.latestPixelBuffer },
                canRunPlan: { inputReadiness.canSendInput },
                readinessMessage: { inputReadiness.canSendInput ? nil : inputReadiness.message },
                onSendText: { if inputReadiness.canSendInput { inputController.insertText($0) } },
                onSendKey: { keyCode in
                    guard inputReadiness.canSendInput else { return }
                    inputController.keyEvent(keyCode: keyCode, action: .down, modifiers: [])
                    inputController.keyEvent(keyCode: keyCode, action: .up, modifiers: [])
                }
            )
        }
    }

    // MARK: - Window toolbar (native title-bar chrome)

    @ToolbarContentBuilder
    private var sessionWindowToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { showsConnectionDetails.toggle() } label: {
                SessionToolbarStatusPill(hostName: hostDisplayName,
                    qualityColor: inputReadiness == .reconnecting ? .orange : networkQualityColor,
                    qualityLabel: inputReadiness == .reconnecting ? "Reconnecting" : coordinator.activeQualityPreset.rawValue.capitalized,
                    differentiateWithoutColor: differentiateWithoutColor)
                    .frame(maxWidth: isCompactToolbar ? 170 : 220)
            }
            .buttonStyle(.plain)
            .help("Connection details")
            .popover(isPresented: $showsConnectionDetails) {
                MacConnectionDetails(hostName: hostDisplayName,
                    transportConnected: coordinator.phase == .receiving || coordinator.phase == .waitingForMedia,
                    receivingVideo: rendererVM.isReceiving, readiness: inputReadiness,
                    keyboardFocused: keyboardFocused, unavailable: unavailableFeatures)
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                if !isAppStreamingOnlyHost {
                    let availableDisplays = desktopDisplays.isEmpty ? displayLayoutVM.displays : desktopDisplays
                    ForEach(availableDisplays) { display in
                        let isSelected = !showsAppBrowser
                            && appStream.streamedWindow == nil
                            && displayLayoutVM.selectedDisplayID == display.id
                        Button { requestDesktop(to: display.id) } label: {
                            Label(display.name, systemImage: isSelected ? "checkmark" : "display")
                        }
                        .disabled(isSelected && !multiActive)
                    }
                    if availableDisplays.count > 1,
                       !showsAppBrowser,
                       appStream.streamedWindow == nil,
                       coordinator.negotiatedCapabilities?.supportsMultiDisplay == true {
                        Divider()
                        Button(action: toggleMultiDisplay) {
                            Label(multiActive ? "Show One Display" : "Show All Displays",
                                  systemImage: multiActive ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
                        }
                    }
                    Divider()
                } else {
                    Text("Desktop requires an updated Vamp Sync host.")
                    Divider()
                }
                if coordinator.negotiatedCapabilities?.supportsAppStreaming == true {
                    Button("Choose an app…", action: browseApps)
                        .keyboardShortcut("a", modifiers: [.control, .option])
                }
                if appStream.streamedWindow != nil, appStream.supportsAdaptiveSizing {
                    Divider()
                    Menu("Window Size") {
                        Button {
                            appStream.setSizingMode(.adaptive)
                        } label: {
                            Label("Adaptive resize", systemImage: appStream.sizingMode == .adaptive ? "checkmark" : "rectangle.arrowtriangle.2.inward")
                        }
                        Button {
                            appStream.setSizingMode(.original)
                        } label: {
                            Label("Original Size", systemImage: appStream.sizingMode == .original ? "checkmark" : "1.magnifyingglass")
                        }
                    }
                }
            } label: {
                Label(isAppStreamingOnlyHost || appStream.streamedWindow != nil || showsAppBrowser ? "App" : "Desktop",
                      systemImage: isAppStreamingOnlyHost || appStream.streamedWindow != nil || showsAppBrowser ? "macwindow" : "display")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .disabled(displayLayoutVM.isSwitchingDisplay)
            .help("Choose the full desktop or an application window")
        }
        ToolbarItem(placement: .primaryAction) { sessionToolbarDisplaySizingMenu }
        ToolbarItem(placement: .primaryAction) {
            MacSessionAccessButton(viewOnly: viewOnlyBinding,
                readiness: inputReadiness, keyboardFocused: keyboardFocused)
        }
        ToolbarItem(placement: .primaryAction) {
            MacSessionToolsMenu(actions: sessionActions, canSendInput: inputReadiness.canSendInput,
                sendKey: { key in
                    guard inputReadiness.canSendInput else { return }
                    inputController.keyPress(keyCode: key.keyCode, modifiers: key.modifiers)
                }, showKeyboardHelp: { showsKeyboardHelp = true }, showsStats: $environment.showsStatsOverlay, quickActionID: $preferences.quickActionID)
        }
        if !isCompactToolbar, let quick = sessionActions.first(where: { $0.id == preferences.quickActionID }) {
            ToolbarItem(placement: .primaryAction) { MacSessionQuickAction(action: quick) }
        }
        ToolbarItem(placement: .primaryAction) {
            SessionToolbarDisconnectButton { Task { await coordinator.endSession() } }
        }
    }

    private var unavailableFeatures: [String] {
        var features: [String] = []
        if coordinator.negotiatedCapabilities?.supportsTerminal != true { features.append("Terminal") }
        if coordinator.negotiatedCapabilities?.supportsAudio != true { features.append("Remote audio") }
        if !effectiveClipboardEnabled { features.append("Clipboard (disabled)") }
        if !fileTransferEnabled { features.append("File transfer (disabled in Settings)") }
        return features
    }

    private var sessionActions: [MacSessionAction] {
        var actions: [MacSessionAction] = [
            .init(id: "quality", title: "Stream Quality…", symbol: "dial.high",
                  enabled: coordinator.phase == .receiving, perform: { showsQualitySettings = true }),
            .init(id: "markup", title: isMarkupEnabled ? "Hide Local Markup" : "Local Markup Overlay", symbol: "pencil.tip.crop.circle",
                  enabled: activeVideoRenderer.hasDecodedFrame && !showsAppBrowser,
                  perform: { isMarkupEnabled.toggle() }),
            .init(id: "laser", title: isLaserPointerEnabled ? "Hide Laser Pointer" : "Laser Pointer",
                  symbol: "cursorarrow.rays",
                  enabled: activeVideoRenderer.hasDecodedFrame && !showsAppBrowser,
                  perform: { isLaserPointerEnabled.toggle() }),
            .init(id: "pictureInPicture",
                  title: pictureInPicture.isActive ? "Exit Picture in Picture" : "Picture in Picture",
                  symbol: pictureInPicture.isActive ? "pip.exit" : "pip.enter",
                  enabled: activeVideoRenderer.hasDecodedFrame && !showsAppBrowser,
                  perform: togglePictureInPicture)
        ]
        if effectiveClipboardEnabled && MacDistributionPolicy.allowsRemoteChanges {
            actions.append(.init(id: "pasteClipboard", title: "Paste Clipboard to Host (⌘V)", symbol: "doc.on.clipboard.fill",
                enabled: inputReadiness.canSendInput, perform: {
                    pasteClipboardToHost()
                }))
            actions.append(.init(id: "sendClipboard", title: "Send Clipboard to Host", symbol: "doc.on.clipboard",
                enabled: inputReadiness.canSendInput, shortcut: "v", perform: {
                    guard inputReadiness.canSendInput else { return }; clipboardSync.pushToHost()
                }))
            // Fetch Clipboard depends on dataChannelReady (not video readiness or View Only).
            actions.append(.init(id: "fetchClipboard", title: "Fetch Clipboard from Host", symbol: "clipboard",
                enabled: dataChannelReady, shortcut: "c", perform: {
                    guard dataChannelReady else { return }; clipboardSync.requestFromHost()
                }))
        }
        if MacDistributionPolicy.allowsRemoteChanges {
            actions.append(.init(id: "missionControl", title: "Mission Control", symbol: "macwindow.on.rectangle",
                enabled: inputReadiness.canSendInput, perform: {
                    _ = coordinator.sendShortcut(.missionControl)
                }))
            actions.append(.init(id: "spaceLeft", title: "Previous Desktop", symbol: "chevron.left.2",
                enabled: inputReadiness.canSendInput, perform: {
                    _ = coordinator.sendShortcut(.spaceLeft)
                }))
            actions.append(.init(id: "spaceRight", title: "Next Desktop", symbol: "chevron.right.2",
                enabled: inputReadiness.canSendInput, perform: {
                    _ = coordinator.sendShortcut(.spaceRight)
                }))
            actions.append(.init(id: "lockMac", title: "Lock Remote Mac", symbol: "lock",
                enabled: inputReadiness.canSendInput, perform: {
                    _ = coordinator.sendShortcut(.lockScreen)
                }))
            actions.append(.init(id: "sleepMac", title: "Put Remote Mac to Sleep", symbol: "moon.zzz",
                enabled: coordinator.phase == .receiving, perform: {
                    if coordinator.sendShortcut(.sleepMac) {
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(600))
                            await coordinator.endSession()
                        }
                    }
                }))
        }
        actions.append(.init(id: "screenshot", title: "Save Screenshot…", symbol: "camera",
            enabled: activeVideoRenderer.hasDecodedFrame, shortcut: "s", perform: captureScreenshot))
        actions.append(.init(id: "shareScreenshot", title: "Share Screenshot…", symbol: "square.and.arrow.up",
            enabled: activeVideoRenderer.hasDecodedFrame, perform: shareScreenshot))
        // File Transfer depends on dataChannelReady (works during video stall or View Only).
        if fileTransferEnabled && MacDistributionPolicy.allowsRemoteChanges {
            actions.append(.init(id: "file", title: "Send Files…", symbol: "arrow.up.doc",
                enabled: dataChannelReady, perform: {
                    guard dataChannelReady else { return }; presentSendFilePicker()
                }))
        }
        // Terminal Mode depends on dataChannelReady (works during video stall or View Only).
        if coordinator.negotiatedCapabilities?.supportsTerminal == true && MacDistributionPolicy.allowsRemoteChanges {
            actions.append(.init(id: "terminal", title: "Open Terminal…", symbol: "terminal",
                enabled: dataChannelReady, shortcut: "t", perform: { isTerminalPresented = true }))
        }
        // Screen AI reads the current frame and proposes a plan. Running that plan is
        // gated inside MacScreenAIView by `canRunPlan` (false in View Only / locked),
        // so the read-only viewer stays available in App Store builds too.
        actions.append(.init(id: "screenAI", title: "Screen AI…", symbol: "sparkles",
            enabled: activeVideoRenderer.hasDecodedFrame, perform: { showScreenAI = true }))
        if coordinator.negotiatedCapabilities?.supportsAudio == true {
            actions.append(.init(id: "audio", title: audioRenderer.isMuted ? "Unmute Remote Audio" : "Mute Remote Audio",
                symbol: audioRenderer.isMuted ? "speaker.slash" : "speaker.wave.2", perform: { audioRenderer.isMuted.toggle() }))
        }
        actions.append(.init(id: "exportSupportBundle", title: "Export Support Bundle…", symbol: "square.and.arrow.up",
            enabled: true, perform: exportSupportBundle))
        return actions
    }

    /// First-class Fit Display control. Kept as its own toolbar item so its
    /// help tag cannot leak onto Screen AI (AppKit collapses `.help` when
    /// several buttons share one `ToolbarItem`).
    private var sessionToolbarDisplaySizingMenu: some View {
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

            Button {
                if displayMode == .actualSize {
                    resizeWindowToActualSize()
                } else {
                    matchWindowToDisplay()
                }
            } label: {
                Label("Match Window to Display", systemImage: "aspectratio")
            }
            .disabled(rendererVM.frameSize == nil)
            .help(displayMode == .actualSize
                  ? "Resize the window so the stream renders 1:1"
                  : "Resize the window to the display's aspect ratio")

            Divider()

            Button {
                floatsOnTop.toggle()
            } label: {
                Label(
                    floatsOnTop ? "Exit Float on Top" : "Float Window on Top",
                    systemImage: floatsOnTop ? "pip.exit" : "pip.enter"
                )
            }
            .help("Keep this remote Mac window floating above other apps across Spaces (⌃⌘P)")
        } label: {
            SessionToolbarToggleLabel(
                title: isCompactToolbar ? compactDisplaySizingTitle : displaySizingTitle,
                systemImage: displaySizingSymbol,
                isActive: displayMode != .fitDisplay
            )
        }
        .menuStyle(.borderlessButton)
        .help(displaySizingHelp)
        .accessibilityLabel("Remote display sizing")
        .accessibilityValue(displaySizingTitle)
    }

    private var compactDisplaySizingTitle: String {
        switch displayMode {
        case .fitDisplay: "Fit"
        case .fillScreen: "Fill"
        case .actualSize: "1:1"
        }
    }

    private var displaySizingTitle: String {
        switch displayMode {
        case .fitDisplay: return "Fit Display"
        case .fillScreen: return "Fill Window"
        case .actualSize: return "Actual Size"
        }
    }

    private var displaySizingSymbol: String {
        switch displayMode {
        case .fitDisplay: return "rectangle.inset.filled"
        case .fillScreen: return "arrow.up.left.and.arrow.down.right"
        case .actualSize: return "1.magnifyingglass"
        }
    }

    private var displaySizingHelp: String {
        switch displayMode {
        case .fitDisplay: return "Fit Display — show the whole remote screen"
        case .fillScreen: return "Fill Window — edges may be cropped"
        case .actualSize: return "Actual Size — 1:1 remote pixels"
        }
    }

    private var appStreamedAppName: String? {
        if case .streaming(_, let name) = appStream.status { return name }
        return nil
    }

    /// "2560×1440 @ 60 fps" for the quality sheet — the dimensions the host is
    /// actually encoding right now, plus the measured frame rate. An app-window
    /// stream reports the window's own size instead of the desktop display's.
    private var liveStreamDescription: String? {
        guard activeVideoRenderer.hasDecodedFrame else { return nil }
        let size: DesktopSize?
        if let window = appStream.streamedWindow {
            size = DesktopSize(width: window.pointWidth * window.scale,
                               height: window.pointHeight * window.scale)
        } else if multiActive && multiDisplay.focusedWireID != 0 {
            size = activeVideoRenderer.frameSize
                ?? multiDisplayDescriptor(forWireID: multiDisplay.focusedWireID)?.pixelSize
        } else {
            size = activeVideoRenderer.frameSize
                ?? displayLayoutVM.selectedStreamConfiguration?.streamSize
                ?? displayLayoutVM.selectedDisplay?.pixelSize
        }
        guard let size, size.width > 0, size.height > 0 else { return nil }
        let fps = statsVM.metrics.framesPerSecond.map { Int($0.rounded()) }
        return fps.map { "Now streaming \(Int(size.width))×\(Int(size.height)) @ \($0) fps" }
            ?? "Now streaming \(Int(size.width))×\(Int(size.height))"
    }

    private func matchWindowToDisplay() {
        guard let frameSize = activeVideoRenderer.frameSize,
              frameSize.width > 0,
              frameSize.height > 0,
              let window = NSApp.keyWindow,
              !window.styleMask.contains(.fullScreen),
              let screen = window.screen ?? NSScreen.main else { return }

        let currentContent = window.contentRect(forFrameRect: window.frame)
        let streamAspect = frameSize.width / frameSize.height
        let maximumContentHeight = max(320, screen.visibleFrame.height - (window.frame.height - currentContent.height))

        var targetContentSize = NSSize(
            width: currentContent.width,
            height: currentContent.width / streamAspect
        )
        if targetContentSize.height > maximumContentHeight {
            targetContentSize.height = maximumContentHeight
            targetContentSize.width = maximumContentHeight * streamAspect
        }

        var targetContent = currentContent
        targetContent.size = targetContentSize
        var targetFrame = window.frameRect(forContentRect: targetContent)
        targetFrame.origin.x = min(
            max(window.frame.minX, screen.visibleFrame.minX),
            screen.visibleFrame.maxX - targetFrame.width
        )
        targetFrame.origin.y = min(
            max(window.frame.maxY - targetFrame.height, screen.visibleFrame.minY),
            screen.visibleFrame.maxY - targetFrame.height
        )
        window.setFrame(targetFrame, display: true, animate: true)
    }

    /// Resizes the session window so the stream renders at its native 1:1
    /// size (Actual Size). If the stream is larger than the visible screen
    /// area, the window clamps to the largest aspect-preserving size that
    /// fits — the same fallback the content-rect mapper uses.
    private func resizeWindowToActualSize(in target: NSWindow? = nil) {
        guard let frameSize = activeVideoRenderer.frameSize,
              frameSize.width > 0,
              frameSize.height > 0,
              let window = target ?? NSApp.keyWindow,
              !window.styleMask.contains(.fullScreen),
              let screen = window.screen ?? NSScreen.main else { return }

        let scale = screen.backingScaleFactor
        let currentContent = window.contentRect(forFrameRect: window.frame)
        let chromeHeight = window.frame.height - currentContent.height
        let maximumContentHeight = max(320, screen.visibleFrame.height - chromeHeight)
        let maximumContentWidth = screen.visibleFrame.width

        var targetContentSize = NSSize(
            width: frameSize.width / scale,
            height: frameSize.height / scale
        )
        if targetContentSize.width > maximumContentWidth || targetContentSize.height > maximumContentHeight {
            let streamAspect = frameSize.width / frameSize.height
            targetContentSize.width = min(maximumContentWidth, maximumContentHeight * streamAspect)
            targetContentSize.height = targetContentSize.width / streamAspect
        }

        var targetContent = currentContent
        targetContent.size = targetContentSize
        var targetFrame = window.frameRect(forContentRect: targetContent)
        targetFrame.origin.x = min(
            max(window.frame.minX, screen.visibleFrame.minX),
            screen.visibleFrame.maxX - targetFrame.width
        )
        targetFrame.origin.y = min(
            max(window.frame.maxY - targetFrame.height, screen.visibleFrame.minY),
            screen.visibleFrame.maxY - targetFrame.height
        )
        window.setFrame(targetFrame, display: true, animate: true)
    }

    // MARK: - Multi-display (Tier 4a)

    private var currentPrimaryDisplayID: String? {
        displayLayoutVM.hostSelectedDisplayID
            ?? displayLayoutVM.layout?.displays.first(where: \.isPrimary)?.id
            ?? displayLayoutVM.layout?.displays.first?.id
    }

    private func multiDisplayOrdered(from displays: [DisplayDescriptor]) -> [DisplayDescriptor] {
        let primary = currentPrimaryDisplayID
        return Array(
            (displays.filter { $0.id == primary } + displays.filter { $0.id != primary })
                .prefix(MultiDisplayRenderer.maxStreamedDisplays)
        )
    }

    private func multiDisplayLabels(for ordered: [DisplayDescriptor]) -> [UInt8: String] {
        var labels: [UInt8: String] = [:]
        for (index, display) in ordered.enumerated() {
            labels[UInt8(index)] = "\(display.name) · \(Int(display.frame.size.width))×\(Int(display.frame.size.height))"
        }
        return labels
    }

    private func exitMultiDisplay(notifyHost: Bool) {
        let hadMulti = multiActive || multiDisplay.focusedWireID != 0 || !multiDisplay.secondaryWireIDs.isEmpty
        multiActive = false
        multiDisplay.stopAll()
        refreshMapping()
        if notifyHost, hadMulti, let primary = currentPrimaryDisplayID {
            coordinator.setStreamedDisplays([primary])
        }
    }

    private func toggleMultiDisplay() {
        let displays = displayLayoutVM.layout?.displays ?? []
        guard displays.count > 1,
              coordinator.negotiatedCapabilities?.supportsMultiDisplay == true,
              currentPrimaryDisplayID != nil else { return }
        if multiActive {
            exitMultiDisplay(notifyHost: true)
        } else {
            let ordered = multiDisplayOrdered(from: displays)
            coordinator.setStreamedDisplays(ordered.map(\.id))
            multiDisplay.setActive(count: ordered.count, labels: multiDisplayLabels(for: ordered))
            multiActive = true
        }
    }

    private func focusDisplay(_ wireID: UInt8) {
        multiDisplay.focus(wireID)
        refreshMapping()
        didAutoFitActualSize = false
        if displayMode == .actualSize {
            resizeWindowToActualSize()
        }
    }

    private var cycleRemoteDisplayHandler: ((Int) -> Void)? {
        let availableDisplays = desktopDisplays.isEmpty ? displayLayoutVM.displays : desktopDisplays
        guard !isAppStreamingOnlyHost,
              !showsAppBrowser,
              appStream.streamedWindow == nil,
              availableDisplays.count > 1 else { return nil }
        return { delta in
            guard !displayLayoutVM.isSwitchingDisplay else { return }
            let count = availableDisplays.count
            let currentIdx = displayLayoutVM.selectedDisplayID.flatMap { id in
                availableDisplays.firstIndex(where: { $0.id == id })
            } ?? 0
            let nextIdx = ((currentIdx + delta) % count + count) % count
            requestDesktop(to: availableDisplays[nextIdx].id)
        }
    }

    /// The display whose stream rides the given wire ID in multi-display mode:
    /// wire 0 is the primary/selected display, then the remaining displays in
    /// the same order `toggleMultiDisplay` handed the host.
    private func multiDisplayDescriptor(forWireID wireID: UInt8) -> DisplayDescriptor? {
        guard multiActive else { return nil }
        let displays = displayLayoutVM.layout?.displays ?? []
        guard displays.count > 1 else { return nil }
        let ordered = multiDisplayOrdered(from: displays)
        guard Int(wireID) < ordered.count else { return nil }
        return ordered[Int(wireID)]
    }

    /// Bridges the manager's optional prompt to the alert's Bool binding; a
    /// dismissal that isn't an explicit Accept counts as a decline.
    private var incomingFilePromptBinding: Binding<Bool> {
        Binding(
            get: { fileTransferManager.incomingPrompt != nil },
            set: { isPresented in
                if !isPresented, fileTransferManager.incomingPrompt != nil {
                    fileTransferManager.rejectIncomingTransfer()
                }
            }
        )
    }

    // MARK: - Overlays

    private var waitingForVideoOverlay: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text(displayLayoutVM.isSwitchingDisplay ? "Switching display…" : "Waiting for video…")
                .font(.title3.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private var reconnectOverlay: some View {
        let status = reconnectCoordinator.reconnectStatus
        let isActivelyRetrying = reconnectCoordinator.isReconnecting || coordinator.isReconnectInProgress
        let detailError = status.lastError ?? coordinator.errorMessage
        // No full-frame scrim — keep the last remote frame at full brightness.
        return VStack(spacing: 14) {
            if isActivelyRetrying {
                ProgressView()
                    .controlSize(.large)
            } else {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text(isActivelyRetrying ? "Connection lost — reconnecting…" : "Connection lost")
                .font(.headline)
                .foregroundStyle(.primary)
            if isActivelyRetrying, status.maxAttempts > 0, status.attempt > 0 {
                Text("Attempt \(status.attempt) of \(status.maxAttempts)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let error = detailError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            HStack(spacing: 12) {
                Button("Retry Now") { reconnectCoordinator.retryNow() }
                    .buttonStyle(.borderedProminent)
                Button("Disconnect", role: .destructive) {
                    reconnectCoordinator.cancelReconnect()
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .padding(.top, 2)
        }
        .padding(32)
        .macGlassSurface(
            in: RoundedRectangle(cornerRadius: MacBrand.cardCornerRadius, style: .continuous),
            isInteractive: true
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var networkQualityColor: Color {
        switch statsVM.quality {
        case .excellent, .good: return .green
        case .fair: return .yellow
        case .poor: return .red
        case .reconnecting: return .orange
        }
    }

    // MARK: - Session lifecycle

    /// Vamp Sync publishes its app registry only on request, and capabilities
    /// can land either side of this view appearing — so this runs from both
    /// `onAppear` and the capability change.
    private func startAppStreamingIfNeeded() {
        guard isAppStreamingOnlyHost else { return }
        guard MacDistributionPolicy.allowsAppWindowStreaming(to: coordinator.lastEndpoint) else {
            appStreamBlocked = true
            return
        }
        appStream.start()
        if case .idle = appStream.status {
            appStream.requestApplicationList()
        }
    }

    /// After a dropped connection the host starts on its desktop. Go back to the app window
    /// that was open instead of showing the whole desktop.
    private func resumeAppWindowIfNeeded() {
        guard coordinator.activeSessionID != nil, appStream.hasPendingResume,
              case .idle = appStream.status,
              MacDistributionPolicy.allowsAppWindowStreaming(to: coordinator.lastEndpoint) else { return }
        appStream.start()
        appStream.requestApplicationList()
    }

    private func startSession() {
        if sessionActivity == nil {
            sessionActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiatedAllowingIdleSystemSleep],
                reason: "Active Vamp Control remote desktop session"
            )
        }
        startAppStreamingIfNeeded()
        inputController.sessionID = coordinator.activeSessionID
        inputController.isEnabled = inputReadiness.canSendInput
        didAutoFitActualSize = false
        refreshMapping()

        // Reconnect: drive recovery through the session coordinator's full connect
        // flow (so phase transitions back to .receiving cleanly), mirroring iOS.
        reconnectCoordinator.onPerformReconnect = { [weak coordinator] in
            guard let coordinator else { throw ReconnectError.coordinatorDeallocated }
            // A network change can restore the session before this retry fires; starting over
            // would drop a session that works. A lost one is always in `.error`.
            if coordinator.phase == .receiving || coordinator.phase == .waitingForMedia { return }
            try await coordinator.forceReconnectLast()
        }
        // When reconnect is exhausted or the user cancels it, end the session.
        reconnectCoordinator.onRequestSessionDisconnect = { [weak coordinator] in
            Task { await coordinator?.endSession() }
        }
        reconnectCoordinator.startObserving()
        if let sessionID = coordinator.activeSessionID {
            recordReconnectState(sessionID: sessionID)
        }

        rendererVM.onNeedsKeyframe = { [weak coordinator] in
            coordinator?.requestKeyframeRefresh(reason: "decoder requested keyframe")
        }
        multiDisplay.onNeedsKeyframe = { [weak coordinator] in
            coordinator?.requestKeyframeRefresh(reason: "secondary display keyframe")
        }
        rendererVM.startReceiving()

        audioRenderer.start()
        coordinator.onAudioFrame = { [weak audioRenderer] message in
            audioRenderer?.receive(message)
        }

        if let sessionID = coordinator.activeSessionID {
            clipboardSync.activate(sessionID: sessionID, send: { [weak coordinator] envelope in
                coordinator?.sendClipboardEnvelope(envelope)
            })
            terminalWorkspace.activate(sessionID: sessionID, send: { [weak coordinator] envelope in
                try coordinator?.sendTerminalEnvelope(envelope)
            })
        }
        coordinator.onClipboardSync = { [weak clipboardSync] message in
            clipboardSync?.receive(message)
        }
        coordinator.onTerminalReady = { [weak terminalWorkspace] message in
            terminalWorkspace?.receiveReady(message)
        }
        coordinator.onTerminalOutput = { [weak terminalWorkspace] message in
            terminalWorkspace?.receiveOutput(message)
        }
        coordinator.onTerminalClose = { [weak terminalWorkspace] message in
            terminalWorkspace?.receiveClose(message)
        }
        coordinator.onSessionSnapshot = { [weak terminalWorkspace] snapshot in
            terminalWorkspace?.receiveSnapshot(snapshot)
        }
        coordinator.onSessionSyncEvent = { [weak terminalWorkspace] event in
            terminalWorkspace?.receiveSyncEvent(event)
        }

        statsVM.start(refreshInterval: environment.lowPowerModeEnabled ? 1.5 : 1.0)
        fileTransferManager.startObserving()

        displaySwitchObserverTask = Task {
            for await envelope in environment.webRTCSessionManager.receiveDataMessages() {
                guard !Task.isCancelled else { break }
                if envelope.kind == .clipboardAck,
                   let ack = try? envelope.decodeClipboardAck(),
                   ack.sessionID == coordinator.activeSessionID {
                    resolveClipboardAck(accepted: ack.accepted)
                    continue
                }
                if envelope.kind == .virtualDisplayProfile,
                   let result = try? envelope.decodeVirtualDisplayProfileResult(),
                   result.sessionID == coordinator.activeSessionID {
                    showSessionToast(
                        result.accepted ? "Virtual display profile applied" : (result.reason ?? "Virtual display profile rejected"),
                        isError: !result.accepted
                    )
                    continue
                }
                guard envelope.kind == .displaySwitch,
                      let result = try? envelope.decodeDisplaySwitchResult(),
                      result.sessionID == coordinator.activeSessionID,
                      result.senderDeviceID == environment.clientIdentity.id else { continue }
                handleDisplaySwitchResult(result)
            }
        }
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main
        ) { note in
            MainActor.assumeIsolated {
                // Only the window that changed screen, and only if it shows this stream. Using the
                // key window moved whichever window the user was in (Settings, the host list).
                guard let changed = note.object as? NSWindow, macWindowHostsRemoteStream(changed) else { return }
                // The session view is a struct, so this closure can't weakly capture
                // it; read live state from the class references instead, and take the
                // display mode from the per-host preference store so a long-lived
                // observer never acts on a stale copy.
                guard rendererVM.isReceiving,
                      let key = coordinator.lastEndpoint.map({ MacHostNicknameStore.key(for: $0) }),
                      DisplayMappingEngine.DisplayMode(
                        rawValue: MacConnectionPreferenceStore().load(for: key).displayModeRaw
                      ) == .actualSize else { return }
                resizeWindowToActualSize(in: changed)
            }
        }
    }

    // MARK: - Remote unlock

    private var unlockHostKey: String? {
        if let fp = coordinator.connectedHostFingerprint, !fp.isEmpty {
            return "sync:\(fp)"
        }
        if let id = coordinator.lastEndpoint?.id {
            return "sync:\(id.uuidString)"
        }
        if let name = coordinator.connectedHostName, !name.isEmpty {
            return "sync:\(name)"
        }
        return nil
    }

    private var hostLockedOverlay: some View {
        let canUnlock = MacDistributionPolicy.allowsRemoteChanges && coordinator.canOfferRemoteUnlock
        let biometry = MacUnlockCredentialStore.currentBiometry
        let macName = coordinator.connectedHostName ?? "Your Mac"
        let showBiometricCard = canUnlock && hasSavedUnlockPassword && !showsManualUnlockField && MacUnlockCredentialStore.canAuthenticateDeviceOwner
        return ZStack {
            Color.black.opacity(0.78).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.white)
                Text("Unlock your Mac")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                HStack(spacing: 6) {
                    Image(systemName: "laptopcomputer")
                        .font(.caption.weight(.semibold))
                    Text(macName)
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                }
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .macGlassSurface(in: Capsule(), isInteractive: false)

                if !canUnlock {
                    Text(MacDistributionPolicy.allowsRemoteChanges
                         ? "Unlock this Mac in person. Remote unlock is turned off on this Mac."
                         : "Unlock this Mac in person. Remote unlock is not available in the App Store edition.")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                } else if showBiometricCard {
                    Button {
                        Task { await submitBiometricUnlock() }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: biometry.symbolName)
                                .font(.system(size: 15, weight: .semibold))
                            Text(isUnlockSubmitting ? "Unlocking…" : "Unlock with \(biometry.displayName)")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundStyle(.black)
                        .frame(width: 260, height: 40)
                        .background(.white, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isUnlockSubmitting)

                    if let unlockAuthError {
                        Text(unlockAuthError)
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 300)
                    } else if unlockDidNotTake && !isUnlockSubmitting {
                        Text("The Mac is still locked. Your saved password may have changed.")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 300)
                    }

                    HStack(spacing: 16) {
                        Button("Enter Password") {
                            unlockAuthError = nil
                            showsManualUnlockField = true
                            focusUnlockPasswordField()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))

                        Button("Forget Saved") { confirmsForgetUnlockPassword = true }
                        .confirmationDialog(
                            "Forget the saved password for \(macName)?",
                            isPresented: $confirmsForgetUnlockPassword,
                            titleVisibility: .visible
                        ) {
                            Button("Forget Password", role: .destructive) {
                                if let key = unlockHostKey {
                                    MacUnlockCredentialStore.deletePassword(for: key)
                                }
                                hasSavedUnlockPassword = false
                                showsManualUnlockField = true
                                unlockAuthError = nil
                                focusUnlockPasswordField()
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("You will need to type it again to unlock this Mac from here.")
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                    }
                } else {
                    Text("Enter your Mac login password to unlock it remotely.")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                    SecureField("Password", text: $unlockPasswordText)
                        .focused($unlockPasswordFieldFocused)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .macGlassSurface(
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous),
                            isInteractive: true
                        )
                        .foregroundStyle(.white)
                        .frame(maxWidth: 300)
                        .onSubmit { Task { await submitUnlock() } }
                    if MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                        Toggle(isOn: $rememberUnlockPassword) {
                            Label("Save for \(biometry.displayName) Unlock", systemImage: biometry.symbolName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .toggleStyle(.checkbox)
                        .frame(maxWidth: 300, alignment: .leading)
                    }
                    Button {
                        Task { await submitUnlock() }
                    } label: {
                        Text(isUnlockSubmitting ? "Unlocking…" : (rememberUnlockPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner ? "Unlock & Save \(biometry.displayName)" : "Unlock"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 8)
                            .background(
                                Color.accentColor.opacity(unlockPasswordText.isEmpty || isUnlockSubmitting ? 0.4 : 1.0),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(unlockPasswordText.isEmpty || isUnlockSubmitting)
                    if hasSavedUnlockPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                        Button {
                            showsManualUnlockField = false
                            Task { await submitBiometricUnlock() }
                        } label: {
                            Label("Use \(biometry.displayName) instead", systemImage: biometry.symbolName)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                    }
                    if let unlockAuthError {
                        Text(unlockAuthError)
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 300)
                    }
                    if unlockDidNotTake && !isUnlockSubmitting {
                        Text("The Mac is still locked. Check the password and try again.")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 300)
                    }
                }
            }
            .padding(32)
            .macGlassSurface(in: RoundedRectangle(cornerRadius: 22, style: .continuous), isInteractive: false)
        }
        .task(id: unlockHostKey) {
            refreshSavedUnlockState()
            if canUnlock, hasSavedUnlockPassword, !showsManualUnlockField, !didAutoPromptBiometricUnlock,
               MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                didAutoPromptBiometricUnlock = true
                await submitBiometricUnlock()
            } else if canUnlock {
                focusUnlockPasswordField()
            }
        }
        .onDisappear {
            didAutoPromptBiometricUnlock = false
        }
    }

    private func refreshSavedUnlockState() {
        if let key = unlockHostKey {
            hasSavedUnlockPassword = MacUnlockCredentialStore.hasSavedPassword(for: key)
        } else {
            hasSavedUnlockPassword = false
        }
    }

    @MainActor
    private func submitBiometricUnlock() async {
        guard MacDistributionPolicy.allowsRemoteChanges,
              coordinator.canOfferRemoteUnlock,
              let key = unlockHostKey,
              let targetSessionID = coordinator.activeSessionID,
              coordinator.hostLockState == .lockedOrLoginWindow,
              !isUnlockSubmitting else { return }
        unlockAuthError = nil
        unlockDidNotTake = false
        do {
            let password = try await MacUnlockCredentialStore.authenticateAndLoadPassword(
                for: key,
                macName: coordinator.connectedHostName ?? "your Mac"
            )
            // Re-verify target host, active session, and lock state after the async Touch ID prompt.
            guard unlockHostKey == key,
                  coordinator.activeSessionID == targetSessionID,
                  coordinator.hostLockState == .lockedOrLoginWindow,
                  MacDistributionPolicy.allowsRemoteChanges,
                  coordinator.canOfferRemoteUnlock else { return }
            isUnlockSubmitting = true
            coordinator.sendUnlockPassword(password)
            unlockWatchdogTask?.cancel()
            unlockWatchdogTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                isUnlockSubmitting = false
                unlockDidNotTake = coordinator.hostLockState == .lockedOrLoginWindow
            }
        } catch MacUnlockCredentialStore.AuthError.cancelled {
            // Dismissed by user.
        } catch {
            unlockAuthError = error.localizedDescription
        }
    }

    @MainActor
    private func submitUnlock() async {
        guard MacDistributionPolicy.allowsRemoteChanges,
              coordinator.canOfferRemoteUnlock,
              let targetSessionID = coordinator.activeSessionID,
              coordinator.hostLockState == .lockedOrLoginWindow,
              !unlockPasswordText.isEmpty,
              !isUnlockSubmitting else { return }
        unlockDidNotTake = false
        unlockAuthError = nil
        let password = unlockPasswordText
        let shouldSave = rememberUnlockPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner
        let hostKey = unlockHostKey
        let biometry = MacUnlockCredentialStore.currentBiometry
        let macName = coordinator.connectedHostName ?? "your Mac"

        if shouldSave, let hostKey {
            do {
                try await MacUnlockCredentialStore.authenticateDeviceOwner(
                    reason: "Save password for \(biometry.displayName) Unlock on \(macName)"
                )
                guard unlockHostKey == hostKey,
                      coordinator.activeSessionID == targetSessionID,
                      coordinator.hostLockState == .lockedOrLoginWindow else { return }
                hasSavedUnlockPassword = MacUnlockCredentialStore.savePassword(password, for: hostKey)
            } catch MacUnlockCredentialStore.AuthError.cancelled {
                return
            } catch {
                unlockAuthError = error.localizedDescription
                return
            }
        }

        guard coordinator.activeSessionID == targetSessionID,
              coordinator.hostLockState == .lockedOrLoginWindow else { return }
        isUnlockSubmitting = true
        unlockPasswordText = ""
        coordinator.sendUnlockPassword(password)
        // Surface a warning if the Mac stays locked; NEVER auto-delete the user's Keychain item.
        unlockWatchdogTask?.cancel()
        unlockWatchdogTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            isUnlockSubmitting = false
            if coordinator.hostLockState == .lockedOrLoginWindow {
                unlockDidNotTake = true
                focusUnlockPasswordField()
            }
        }
    }

    private func focusUnlockPasswordField() {
        DispatchQueue.main.async {
            unlockPasswordFieldFocused = true
        }
    }

    private func stopSession() {
        pictureInPicture.close()
        if let sessionActivity {
            ProcessInfo.processInfo.endActivity(sessionActivity)
            self.sessionActivity = nil
        }
        rendererVM.stopReceiving()
        rendererVM.onNeedsKeyframe = nil
        statsVM.stop()
        audioRenderer.stop()
        coordinator.onAudioFrame = nil
        clipboardSync.deactivate()
        coordinator.onClipboardSync = nil
        // Persistent-sessions contract: detach without closing host PTYs on transport teardown.
        terminalWorkspace.deactivate(notifyHost: false)
        coordinator.onTerminalReady = nil
        coordinator.onTerminalOutput = nil
        coordinator.onTerminalClose = nil
        coordinator.onSessionSnapshot = nil
        coordinator.onSessionSyncEvent = nil
        isTerminalPresented = false
        fileTransferManager.stopObserving()
        displaySwitchObserverTask?.cancel()
        displaySwitchObserverTask = nil
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
            self.screenChangeObserver = nil
        }
        reconnectCoordinator.stopObserving()
        reconnectCoordinator.onPerformReconnect = nil
        reconnectCoordinator.onRequestSessionDisconnect = nil
        inputController.teardown()
    }

    /// Preserve everything the reconnect coordinator needs to rebuild the session.
    private func recordReconnectState(sessionID: UUID) {
        reconnectCoordinator.recordSessionState(
            displayID: displayLayoutVM.selectedDisplayID,
            hostName: coordinator.connectedHostName
        )
    }

    private func refreshMapping() {
        // Multi-display focus changes swap the active renderer; keep an open
        // Picture-in-Picture panel pointed at whichever stream is now active.
        if pictureInPicture.isActive {
            pictureInPicture.updateRenderer(activeVideoRenderer, title: hostDisplayName)
        }
        // An app-streamed session shows one window, but the host still publishes
        // its full display layout — mapping pointer input against that would
        // scale every click by the window-to-display ratio and land it in the
        // wrong place. Map against the streamed window instead, as iOS does.
        if let window = appStream.streamedWindow {
            inputController.updateMapping(
                display: Self.descriptor(for: window),
                streamConfiguration: nil
            )
            return
        }
        // Multi-display mode shows the focused display on the main surface, not
        // the currently selected desktop — map against that display so the
        // pointer tracks the picture that is actually on screen.
        if let focused = multiDisplayDescriptor(forWireID: multiDisplay.focusedWireID) {
            inputController.updateMapping(
                display: focused,
                streamConfiguration: nil
            )
            return
        }
        inputController.updateMapping(
            display: displayLayoutVM.selectedDisplay ?? displayLayoutVM.primaryDisplay,
            streamConfiguration: displayLayoutVM.selectedStreamConfiguration
        )
    }

    /// The streamed window presented as a display, so the shared coordinate
    /// mapper can treat an app window exactly like a screen.
    private static func descriptor(
        for window: AppStreamViewModel.StreamedWindow
    ) -> DisplayDescriptor {
        DisplayDescriptor(
            id: window.windowID,
            name: "window",
            frame: DesktopRect(
                origin: DesktopPoint(x: 0, y: 0),
                size: DesktopSize(width: window.pointWidth, height: window.pointHeight)
            ),
            pixelSize: DesktopSize(
                width: window.pointWidth * window.scale,
                height: window.pointHeight * window.scale
            ),
            scaleFactor: window.scale,
            isPrimary: true,
            isActive: true
        )
    }

    private func browseApps() {
        guard MacDistributionPolicy.allowsAppWindowStreaming(to: coordinator.lastEndpoint) else {
            appStreamBlocked = true
            return
        }
        if appStream.streamedWindow == nil && !showsAppBrowser {
            desktopDisplays = displayLayoutVM.displays
        }
        exitMultiDisplay(notifyHost: true)
        browsingApps = true
        appStream.start()
        appStream.backToApps()
    }

    private func requestDesktop(to displayID: String) {
        guard !isAppStreamingOnlyHost, let sessionID = coordinator.activeSessionID,
              coordinator.phase == .receiving || coordinator.phase == .waitingForMedia else { return }
        guard coordinator.negotiatedCapabilities?.supportsAppStreaming == true else {
            requestDisplaySwitch(to: displayID)
            return
        }
        exitMultiDisplay(notifyHost: false)
        pendingDesktopID = displayID
        displayLayoutVM.beginDisplaySwitch(to: displayID)
        do {
            let request = StreamTargetSwitchRequestMessage(sessionID: sessionID,
                target: .display(displayID), launchIfNeeded: false,
                senderDeviceID: environment.clientIdentity.id)
            try environment.webRTCSessionManager.sendDataMessage(try DataChannelEnvelope.streamTargetSwitch(request))
        } catch {
            pendingDesktopID = nil
            displayLayoutVM.failDisplaySwitch(reason: "Could not return to the desktop.", fallbackID: displayLayoutVM.hostSelectedDisplayID)
        }
    }

    // MARK: - Display switching

    private func requestDisplaySwitch(to displayID: String) {
        guard let sessionID = coordinator.activeSessionID else { return }
        guard coordinator.phase == .receiving || coordinator.phase == .waitingForMedia else { return }
        exitMultiDisplay(notifyHost: false)
        displayLayoutVM.beginDisplaySwitch(to: displayID)
        let message = DisplaySwitchRequestMessage(
            sessionID: sessionID,
            targetDisplayID: displayID,
            senderDeviceID: environment.clientIdentity.id
        )
        do {
            try environment.webRTCSessionManager.sendDataMessage(try DataChannelEnvelope.displaySwitch(message))
        } catch {
            displayLayoutVM.failDisplaySwitch(
                reason: "Could not request the display change.",
                fallbackID: displayLayoutVM.hostSelectedDisplayID
            )
        }
    }

    private func handleDisplaySwitchResult(_ result: DisplaySwitchResultMessage) {
        // `ClientSessionCoordinator` owns `displayLayoutVM` updates for validated
        // `.displaySwitch` results; here we reconcile view-local app-browser state.
        switch result.status {
        case .accepted:
            break
        case .completed:
            if pendingDesktopID == result.selectedDisplayID {
                appStream.stop()
                appStream.forgetSelection()
                browsingApps = false
                pendingDesktopID = nil
                desktopDisplays = []
            }
            refreshMapping()
        case .rejected, .failed:
            pendingDesktopID = nil
        }
    }

    // MARK: - Picture in Picture

    /// Toggles the floating read-only stream panel. Local presentation only: the
    /// session window keeps its own renderer and input, and the panel never sends
    /// anything to the host. Available in both distribution channels.
    private func togglePictureInPicture() {
        guard activeVideoRenderer.hasDecodedFrame, !showsAppBrowser else { return }
        if pictureInPicture.isActive {
            pictureInPicture.close()
        } else {
            pictureInPicture.present(
                renderer: activeVideoRenderer,
                title: hostDisplayName,
                sourceWindow: NSApp.keyWindow ?? NSApp.mainWindow
            )
        }
    }

    // MARK: - Screenshot

    /// GPU-backed context shared across captures for converting frames to images.
    private static let screenshotContext = CIContext(options: [.useSoftwareRenderer: false])

    private func recordThumbnail() {
        guard let frame = activeVideoRenderer.latestPixelBuffer, let hostID = coordinator.lastEndpoint?.id else { return }
        MacHostThumbnails.shared.record(frame, for: hostID)
    }

    /// Capture the current remote frame as a PNG off the main actor and let the user choose where to save it.
    private func captureScreenshot() {
        guard let pixelBuffer = activeVideoRenderer.latestPixelBuffer else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = screenshotFileName()
        panel.title = "Save Screenshot"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let context = Self.screenshotContext
            Task {
                let ok = await Task.detached(priority: .userInitiated) {
                    let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
                    guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return false }
                    let rep = NSBitmapImageRep(cgImage: cgImage)
                    rep.size = NSSize(width: cgImage.width, height: cgImage.height)
                    guard let pngData = rep.representation(using: .png, properties: [:]) else { return false }
                    do {
                        try pngData.write(to: url, options: .atomic)
                        return true
                    } catch {
                        return false
                    }
                }.value
                showSessionToast(ok ? "Screenshot saved" : "Couldn't save screenshot", isError: !ok)
            }
        }
    }

    /// Shares the current remote frame through the system share picker (AirDrop, Mail,
    /// Messages, …) — the App Store edition could previously only save a PNG.
    private func shareScreenshot() {
        guard let pixelBuffer = activeVideoRenderer.latestPixelBuffer else { return }
        let context = Self.screenshotContext
        let fileName = screenshotFileName()
        Task {
            let url = await Task.detached(priority: .userInitiated) { () -> URL? in
                let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
                guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
                let rep = NSBitmapImageRep(cgImage: cgImage)
                rep.size = NSSize(width: cgImage.width, height: cgImage.height)
                guard let pngData = rep.representation(using: .png, properties: [:]) else { return nil }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
                do {
                    try pngData.write(to: url, options: .atomic)
                    return url
                } catch {
                    return nil
                }
            }.value
            guard let url, let view = NSApp.keyWindow?.contentView else {
                showSessionToast("Couldn't prepare screenshot to share", isError: true)
                return
            }
            let picker = NSSharingServicePicker(items: [url])
            picker.show(
                relativeTo: NSRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1),
                of: view,
                preferredEdge: .minY
            )
        }
    }

    private func pasteClipboardToHost() {
        guard inputReadiness.canSendInput, clipboardSync.pushToHost() else { return }
        Task { @MainActor in
            let accepted = await waitForClipboardAck(timeoutMilliseconds: 350)
            guard inputReadiness.canSendInput else { return }
            if accepted {
                _ = coordinator.sendShortcut(.paste)
            } else {
                showSessionToast("Host rejected clipboard paste", isError: true)
            }
        }
    }

    private func waitForClipboardAck(timeoutMilliseconds: UInt64) async -> Bool {
        resolveClipboardAck(accepted: true)
        clipboardAckTimeoutTask?.cancel()
        return await withCheckedContinuation { continuation in
            clipboardAckContinuation = continuation
            clipboardAckTimeoutTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(timeoutMilliseconds))
                // Fallback to optimistic paste for v1 hosts that do not emit clipboardAck.
                resolveClipboardAck(accepted: true)
            }
        }
    }

    private func resolveClipboardAck(accepted: Bool) {
        clipboardAckTimeoutTask?.cancel()
        clipboardAckTimeoutTask = nil
        if let continuation = clipboardAckContinuation {
            clipboardAckContinuation = nil
            continuation.resume(returning: accepted)
        }
    }

    private func sendVirtualDisplayProfileRequest(_ preset: VirtualDisplayProfilePreset) {
        guard MacDistributionPolicy.allowsRemoteChanges,
              let sessionID = coordinator.activeSessionID else { return }
        let request = VirtualDisplayProfileRequest(sessionID: sessionID, preset: preset)
        guard let envelope = try? DataChannelEnvelope.virtualDisplayProfileRequest(request) else { return }
        do {
            try environment.webRTCSessionManager.sendDataMessage(envelope)
            showSessionToast("Requested \(preset.displayName)", isError: false)
        } catch {
            showSessionToast("Couldn't request virtual display profile", isError: true)
        }
    }

    private func exportSupportBundle() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "vamp-control-session-support-bundle.json"
        panel.title = "Export Support Bundle"
        panel.begin { response in
            guard response == .OK, let destinationURL = panel.url else { return }
            let sessionID = coordinator.activeSessionID
            let hostName = hostDisplayName
            let store = environment.eventLogStore
            let capabilities: [String] = {
                guard let caps = coordinator.negotiatedCapabilities else { return [] }
                var list: [String] = ["codec:\(caps.videoCodec.rawValue)"]
                if caps.supportsMultiDisplay { list.append("multiDisplay") }
                if caps.supportsAudio { list.append("audio") }
                if caps.supportsHDR10 { list.append("hdr10") }
                if caps.supportsTerminal { list.append("terminal") }
                if caps.supportsAppStreaming { list.append("appStreaming") }
                if caps.supportsAV1 { list.append("av1") }
                if caps.supportsBinaryFraming { list.append("binaryFraming") }
                if caps.supportsQUICTransport { list.append("quic") }
                if caps.supportsCursorShape { list.append("cursorShape") }
                if caps.supportsVirtualDisplayProfiles { list.append("virtualDisplayProfiles") }
                if caps.supportsTextSharpness { list.append("textSharpness") }
                return list
            }()
            Task {
                let items = await store.recentItems(limit: 500)
                let peer = SupportBundlePeerMetadata(
                    peerID: environment.clientIdentity.id.uuidString,
                    displayName: hostName,
                    role: "client-macos",
                    appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                    osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    transportMode: "webrtc-lan-or-tailscale",
                    negotiatedCapabilities: capabilities
                )
                do {
                    let data = try SupportBundleExporter().encodeBundle(
                        sessionID: sessionID,
                        peer: peer,
                        latency: nil,
                        items: items
                    )
                    try await Task.detached(priority: .userInitiated) {
                        try data.write(to: destinationURL, options: .atomic)
                    }.value
                    showSessionToast("Support bundle exported", isError: false)
                } catch {
                    showSessionToast("Couldn't export support bundle", isError: true)
                }
            }
        }
    }

    private func screenshotFileName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let stamp = formatter.string(from: Date())
        let host = coordinator.connectedHostName.map { " — \($0)" } ?? ""
        return "Vamp Control Screenshot\(host) \(stamp).png"
    }

    // MARK: - Session toast

    private func showSessionToast(_ message: String, isError: Bool) {
        withAnimation(MacBrand.motion(.easeOut(duration: 0.18))) {
            sessionToast = message
            sessionToastIsError = isError
        }
        MacBrand.announce(message)
        // Restart the clock, so a repeated message is not cut short by the first one's timer.
        sessionToastTask?.cancel()
        sessionToastTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation(MacBrand.motion(.easeOut(duration: 0.25))) { sessionToast = nil }
        }
    }

    private func sessionToastView(_ message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(isError ? Color.orange : Color.green)
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .macGlassSurface(in: Capsule())
        .environment(\.colorScheme, .dark)
    }

    // MARK: - File transfer

    private func enqueueFilesToSend(_ urls: [URL]) {
        guard dataChannelReady, !urls.isEmpty else { return }
        pendingSendURLs.append(contentsOf: urls)
        if fileTransferManager.activeTransfer == nil {
            drainNextQueuedFile()
        } else {
            showSessionToast("Queued \(urls.count) file\(urls.count == 1 ? "" : "s") to send", isError: false)
        }
    }

    private func drainNextQueuedFile() {
        guard dataChannelReady, !pendingSendURLs.isEmpty else { return }
        let nextURL = pendingSendURLs.removeFirst()
        fileTransferManager.sendFile(url: nextURL)
    }

    private func presentSendFilePicker() {
        guard dataChannelReady, let targetSession = coordinator.activeSessionID else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.title = "Send Files to Host"
        panel.prompt = "Send"
        panel.begin { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            guard dataChannelReady, coordinator.activeSessionID == targetSession else { return }
            enqueueFilesToSend(panel.urls)
        }
    }

    private func presentReceivedFileSave() {
        guard let pending = fileTransferManager.pendingReceivedFile else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = pending.fileName
        panel.canCreateDirectories = true
        panel.title = "Save Received File"
        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                fileTransferManager.handleReceivedFileSaveResult(.failure(URLError(.cancelled)))
                return
            }
            let sourceURL = pending.url
            Task {
                do {
                    // Offload disk I/O off the main actor; atomic replace protects existing files.
                    try await Task.detached(priority: .userInitiated) {
                        let data = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
                        try data.write(to: url, options: .atomic)
                    }.value
                    fileTransferManager.handleReceivedFileSaveResult(.success(url))
                } catch {
                    fileTransferManager.handleReceivedFileSaveResult(.failure(error))
                }
            }
        }
    }

    private static func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func fileTransferPanel(_ transfer: ClientFileTransferManager.TransferState) -> some View {
        let isActive = fileTransferIsActive(transfer.status)
        let iconName: String = {
            switch transfer.status {
            case .completed: return "checkmark.circle.fill"
            case .failed: return "exclamationmark.triangle.fill"
            default: return transfer.direction == .toMac ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
            }
        }()
        let iconColor: Color = {
            switch transfer.status {
            case .completed: return .green
            case .failed: return .orange
            default: return .white
            }
        }()
        return HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.title3.weight(.semibold))
                .foregroundStyle(iconColor)
            VStack(alignment: .leading, spacing: 4) {
                Text(transfer.fileName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.white)
                if case .sending = transfer.status {
                    ProgressView(value: transfer.progress)
                        .progressViewStyle(.linear)
                        .frame(width: 220)
                } else if case .receiving = transfer.status {
                    ProgressView(value: transfer.progress)
                        .progressViewStyle(.linear)
                        .frame(width: 220)
                }
                Text(fileTransferStatusText(transfer))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
            if isActive {
                Button("Cancel") { fileTransferManager.cancelActiveTransfer() }
                    .controlSize(.small)
            } else {
                if fileTransferManager.pendingReceivedFile != nil {
                    Button("Save…") { fileTransferManager.retrySavingReceivedFile() }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                }
                Button("Dismiss") { fileTransferManager.dismissTransfer() }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .macGlassSurface(in: Capsule(), isInteractive: true)
        .environment(\.colorScheme, .dark)
    }

    private func fileTransferIsActive(_ status: ClientFileTransferManager.TransferState.Status) -> Bool {
        switch status {
        case .preparing, .waitingForMac, .sending, .receiving: return true
        case .completed, .canceled, .failed: return false
        }
    }

    private func fileTransferStatusText(_ transfer: ClientFileTransferManager.TransferState) -> String {
        switch transfer.status {
        case .preparing: return "Preparing file…"
        case .waitingForMac: return "Waiting for \(hostDisplayName) to accept…"
        case .sending:
            return "Sending · \(Self.byteString(transfer.transferredBytes)) / \(Self.byteString(transfer.totalBytes)) (\(Int((transfer.progress * 100).rounded()))%)"
        case .receiving:
            return "Receiving · \(Self.byteString(transfer.transferredBytes)) / \(Self.byteString(transfer.totalBytes)) (\(Int((transfer.progress * 100).rounded()))%)"
        case .completed(let message): return message.isEmpty ? "Completed" : message
        case .canceled: return "Canceled"
        case .failed(let message): return message
        }
    }
}

// MARK: - Session toolbar chrome

struct SessionToolbarStatusPill: View {
    let hostName: String
    let qualityColor: Color
    let qualityLabel: String
    let differentiateWithoutColor: Bool

    /// Every other control in the window desaturates when the window loses key;
    /// a fully saturated status dot in an inactive window reads as the only live
    /// thing on screen.
    @Environment(\.controlActiveState) private var controlActiveState

    private var isWindowActive: Bool { controlActiveState != .inactive }

    private var dotColor: Color {
        isWindowActive ? qualityColor : Color.secondary
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(dotColor).frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(hostName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Connection status")
        .accessibilityValue("\(hostName), \(qualityLabel)")
        .help("\(hostName) · \(qualityLabel) — Connection details")
    }
}

struct SessionToolbarLiveStats: View {
    let framesPerSecond: Double?
    let latencyMs: Double?
    let bitrateKbps: Double?

    var body: some View {
        HStack(spacing: 12) {
            SessionToolbarMetric(
                label: "FPS",
                value: framesPerSecond?.formatted(.number.precision(.fractionLength(0))) ?? "—"
            )
            SessionToolbarMetric(
                label: "Latency",
                value: latencyMs.map {
                    "\($0.formatted(.number.precision(.fractionLength(0)))) ms"
                } ?? "—"
            )
            SessionToolbarMetric(
                label: "Bitrate",
                value: bitrateKbps.map {
                    "\(($0 / 1_000).formatted(.number.precision(.fractionLength(1)))) Mbps"
                } ?? "—"
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .sessionToolbarClusterChrome()
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Connection statistics")
    }
}

struct SessionToolbarMetric: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        VStack(spacing: 1) {
            Text(label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct SessionToolbarIconLabel: View {
    let systemImage: String
    var isActive: Bool = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.85))
            .frame(width: 28, height: 28)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct SessionToolbarToggleLabel: View {
    /// Nil renders icon-only. State toggles carry their meaning in the symbol
    /// and tint; spelling every one out blew the toolbar past the window width,
    /// which pushed items into AppKit's overflow menu where these custom views
    /// render poorly. Mode indicators (display sizing) keep their title.
    let title: String?
    let systemImage: String
    var isActive: Bool = false

    init(title: String? = nil, systemImage: String, isActive: Bool = false) {
        self.title = title
        self.systemImage = systemImage
        self.isActive = isActive
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
            if let title {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, title == nil ? 7 : 9)
        .frame(minHeight: 28)
        .contentShape(Capsule())
    }
}

struct SessionToolbarDisconnectButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "power")
                Text("Disconnect")
            }
                .font(.system(size: 12))
                .padding(.horizontal, 4)
                .frame(height: 26)
        }
        .buttonStyle(.plain)
        .help("Disconnect from host")
        .accessibilityLabel("Disconnect from host")
        .accessibilityHint("Ends the remote session")
    }
}

struct SessionToolbarIconButtonStyle: ButtonStyle {
    var active: Bool = false
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(backgroundFill(pressed: configuration.isPressed))
            }
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(MacBrand.motion(.easeOut(duration: 0.12)), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }

    private func backgroundFill(pressed: Bool) -> Color {
        if active { return Color.accentColor.opacity(0.18) }
        if pressed { return Color.primary.opacity(0.12) }
        if hovering { return Color.primary.opacity(0.08) }
        return .clear
    }
}

struct SessionToolbarToggleButtonStyle: ButtonStyle {
    var active: Bool = false
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.82))
            .background {
                Capsule(style: .continuous)
                    .fill(backgroundFill(pressed: configuration.isPressed))
            }
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(
                        active ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06),
                        lineWidth: 0.5
                    )
            }
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(MacBrand.motion(.easeOut(duration: 0.12)), value: configuration.isPressed)
            .animation(MacBrand.motion(.easeOut(duration: 0.12)), value: active)
            .onHover { hovering = $0 }
    }

    private func backgroundFill(pressed: Bool) -> Color {
        if active { return Color.accentColor.opacity(0.16) }
        if pressed { return Color.primary.opacity(0.1) }
        if hovering { return Color.primary.opacity(0.06) }
        return Color.primary.opacity(0.03)
    }
}

extension View {
    func sessionToolbarClusterChrome() -> some View {
        self
            .background {
                Capsule(style: .continuous)
                    .fill(.quaternary.opacity(0.55))
            }
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
    }
}

/// Whether a window contains this session's video surface.
private func macWindowHostsRemoteStream(_ window: NSWindow) -> Bool {
    func contains(_ view: NSView) -> Bool {
        if view is RemoteStreamNSView { return true }
        return view.subviews.contains(where: contains)
    }
    return window.contentView.map(contains) ?? false
}

// MARK: - Local View-Only markup annotations

private struct MacLocalMarkupStroke: Identifiable {
    let id = UUID()
    var color: Color
    var points: [CGPoint]
}

private struct MacLocalMarkupOverlay: View {
    @Binding var strokes: [MacLocalMarkupStroke]
    @Binding var strokeColor: Color
    let onDone: () -> Void

    @State private var currentPoints: [CGPoint] = []
    private let palette: [Color] = [.red, .yellow, .cyan, .white]

    var body: some View {
        ZStack(alignment: .bottom) {
            Canvas { context, _ in
                for stroke in strokes {
                    draw(points: stroke.points, color: stroke.color, in: &context)
                }
                if !currentPoints.isEmpty {
                    draw(points: currentPoints, color: strokeColor, in: &context)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        currentPoints.append(value.location)
                    }
                    .onEnded { _ in
                        guard !currentPoints.isEmpty else { return }
                        strokes.append(MacLocalMarkupStroke(color: strokeColor, points: currentPoints))
                        currentPoints.removeAll()
                    }
            )

            HStack(spacing: 10) {
                Text("Local Markup")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Divider().frame(height: 16).opacity(0.35)
                ForEach(Array(palette.enumerated()), id: \.offset) { _, color in
                    Button {
                        strokeColor = color
                    } label: {
                        Circle()
                            .fill(color)
                            .frame(width: 16, height: 16)
                            .overlay(
                                Circle()
                                    .strokeBorder(.white, lineWidth: strokeColor == color ? 2 : 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Markup color")
                }
                Divider().frame(height: 16).opacity(0.35)
                Button("Undo") {
                    _ = strokes.popLast()
                }
                .disabled(strokes.isEmpty)
                Button("Clear") {
                    strokes.removeAll()
                }
                .disabled(strokes.isEmpty)
                Button("Done", action: onDone)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .macGlassSurface(in: Capsule(), isInteractive: true)
            .environment(\.colorScheme, .dark)
            .padding(.bottom, 22)
        }
        .ignoresSafeArea()
    }

    private func draw(points: [CGPoint], color: Color, in context: inout GraphicsContext) {
        guard let first = points.first else { return }
        var path = Path()
        path.move(to: first)
        for point in points.dropFirst() {
            path.addLine(to: point)
        }
        context.stroke(
            path,
            with: .color(color),
            style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round)
        )
    }
}
