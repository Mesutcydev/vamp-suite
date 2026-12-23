import SwiftUI
import SharedModels
import SharedProtocol
import SharedUtilities
import TransportWebRTC
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
#if canImport(PhotosUI) && os(iOS)
import PhotosUI
#endif

private extension View {
    @ViewBuilder
    func prFullscreenCompat<Content: View>(
        isPresented: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
#if os(macOS)
        self.sheet(isPresented: isPresented, content: content)
#else
        self.fullScreenCover(isPresented: isPresented, content: content)
#endif
    }
}

@available(iOS 16.1, *)
struct MirrorFullscreenStreamView: View {
    @Environment(\.isPaper) private var isPaper
    let environment: ClientAppEnvironment
    @ObservedObject var rendererVM: VideoRendererViewModel
    @ObservedObject var statsVM: SessionStatsViewModel
    @ObservedObject var pictureInPicture: RemotePictureInPictureController
    let onClose: () -> Void
    /// Opens the app-window browser on the same session. Nil hides the Apps control.
    let onOpenApps: (() -> Void)?
    /// True when returning from app windows: ask the host to switch its display back on appear.
    let restoresDesktop: Bool
    /// Saved desktop display ID captured before browsing app windows.
    let restoreDisplayID: String?
    /// Back to the caller's home with the session still running. Nil makes "Macs" end the session.
    let onMinimize: (() -> Void)?
    let switchableMacs: [ControlMacSwitchOption]
    let onSwitchMac: ((String) -> Void)?

    @StateObject private var interactionVM: RemoteInteractionViewModel
    @StateObject private var multiDisplay: MultiDisplayRenderer
    @StateObject private var cursorModel = LocalCursorModel()
    @State private var multiActive = false
    @ObservedObject private var sessionCoordinator: ClientSessionCoordinator
    @ObservedObject private var displayLayoutViewModel: DisplayLayoutViewModel
    @State private var activeDeckMode: ControlDeckSurfaceMode? = nil
    @State private var deckDragOffset: CGFloat = 0
    @State private var duoDeckMode: ControlDeckSurfaceMode = .trackpad
    @State private var isSystemKeyboardVisible = false
    /// Written on the iPhone keyboard, not sent yet. In memory only.
    @State private var composerDraft = ""
#if os(iOS)
    @StateObject private var dictation = VoiceDictationService()
    @AppStorage(ControlTrackpadSpeed.storageKey) private var trackpadSpeed = ControlTrackpadSpeed.normal
#endif
    private var keyboardOverlayBottomPad: CGFloat {
        isSystemKeyboardVisible ? 0 : deviceSafeAreaInsets.bottom
    }
    private var isDeckOpen: Bool { activeDeckMode != nil }
    @State private var viewportZoom: CGFloat = 1.0
    @State private var viewportOffset: CGSize = .zero
    /// View-only magnification of the modern Pointer-mode preview (the trackpad still drives the
    /// cursor; this only lets the user zoom in to read fine detail). Kept separate from
    /// `viewportZoom` (which is the absolute-mapping zoom used by Gestures-mode `videoLayer`) so the
    /// two clamp models never cross-contaminate.
    @State private var previewZoom: CGFloat = 1.0
    @State private var previewOffset: CGSize = .zero
    @State private var lastPreviewPinch: CGFloat = 1.0
    @State private var lastPreviewDrag: CGSize = .zero
    @State private var isStatsVisible = true
    @StateObject private var annotationStore = AnnotationOverlayStore()
    @StateObject private var bluetoothInput = BluetoothInputController()

    /// Cursorless-capture contract: only when negotiation agreed that the host omits the
    /// macOS cursor from the frames does this surface draw its own local pointer. An
    /// older host still captures the cursor, and drawing on top of it would double it.
    private var usesLocalCursor: Bool {
        sessionCoordinator.negotiatedCapabilities?.supportsCursorlessCapture == true
    }
    @StateObject private var audioRenderer = ClientAudioRenderer()
    @State private var audioMutedBeforePiPPause: Bool?
    @State private var wasMultiActiveBeforePiP = false
    @State private var lastVideoViewSize: CGSize = .zero
    @State private var isControlsHidden = false
    @State private var isBluetoothStatusPresented = false
    @State private var isTerminalModePresented = false
    @State private var isSimulatorTouchMode = false
    @State private var simulatorTouchDragActive = false
    @State private var lastSimulatorTouchPoint: CGPoint = .zero
    @State private var isFullScreenTrackpadOnly = false
    @State private var showsControlsHelp = false
    @State private var showsFullGuide = false
    @AppStorage(ControlGuidanceKeys.sessionTipSeen) private var sessionTipSeen = false
    @State private var unlockPasswordText = ""
    @State private var isUnlockSubmitting = false
    /// The host never reports an unlock result; set when the Mac is still locked afterwards.
    @State private var unlockDidNotTake = false
    @State private var rememberUnlockPassword = true
    @State private var pendingUnlockPasswordToSave: String?
    @State private var unlockAuthError: String?
    @State private var showsManualUnlockField = false
    @State private var confirmsForgetUnlockPassword = false
    @State private var didAutoPromptBiometricUnlock = false
    @State private var hasSavedUnlockPassword = false
    @State private var unlockWatchdogTask: Task<Void, Never>?
    @State private var screenshotStatus = ""
    @State private var transientStatusTask: Task<Void, Never>?
    @State private var showScreenAITools = false
    @StateObject private var terminalSession = ClientTerminalSessionManager()
    @StateObject private var clipboardSync = ClientClipboardSyncManager()
    @StateObject private var fileTransfer: ClientFileTransferManager
    @State private var isFileDropTargeted = false
#if canImport(PhotosUI) && os(iOS)
    @State private var isPhotoPickerPresented = false
    @State private var selectedPhotoItem: PhotosPickerItem?
#endif
    @State private var transferAutoDismissTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let screenshotService = SessionScreenshotService()
    /// "classic" (default) keeps this view's existing fullscreen UI; "modern" uses the portrait trackpad layout.
    @AppStorage("client.ui.streamingUITheme") private var streamingUITheme = "classic"
    /// An open foldable's crease. Half-folded, the session becomes the deck (`deckStreamContent`).
    @State private var fold: ControlFold?
    /// Read by Home's fold tip: once the deck has been used, the tip stops explaining it.
    @AppStorage("control.duo.deckLearned") private var deckLearned = false
    @State private var modernInputMode: ModernInputMode = .pointer
    private enum ModernInputMode { case pointer, gestures }

    init(
        environment: ClientAppEnvironment,
        rendererVM: VideoRendererViewModel,
        statsVM: SessionStatsViewModel,
        pictureInPicture: RemotePictureInPictureController,
        onClose: @escaping () -> Void,
        onOpenApps: (() -> Void)? = nil,
        restoresDesktop: Bool = false,
        restoreDisplayID: String? = nil,
        onMinimize: (() -> Void)? = nil,
        switchableMacs: [ControlMacSwitchOption] = [],
        onSwitchMac: ((String) -> Void)? = nil
    ) {
        self.environment = environment
        self.rendererVM = rendererVM
        self.statsVM = statsVM
        self.pictureInPicture = pictureInPicture
        self.onClose = onClose
        self.onOpenApps = onOpenApps
        self.restoresDesktop = restoresDesktop
        self.restoreDisplayID = restoreDisplayID
        self.onMinimize = onMinimize
        self.switchableMacs = switchableMacs
        self.onSwitchMac = onSwitchMac
        self.sessionCoordinator = environment.sessionCoordinator
        self.displayLayoutViewModel = environment.displayLayoutViewModel
        _interactionVM = StateObject(
            wrappedValue: RemoteInteractionViewModel(
                webRTCSessionManager: environment.webRTCSessionManager,
                displayLayoutViewModel: environment.displayLayoutViewModel
            )
        )
        _multiDisplay = StateObject(wrappedValue: MultiDisplayRenderer(
            webRTCSessionManager: environment.webRTCSessionManager, primary: rendererVM
        ))
        _fileTransfer = StateObject(wrappedValue: ClientFileTransferManager(
            webRTCSessionManager: environment.webRTCSessionManager,
            sessionCoordinator: environment.sessionCoordinator,
            clientIdentity: environment.clientIdentity
        ))
    }

    // MARK: - Multi-display (Tier 4a)

    // Anchored at the TOP, clear of the bottom session control bar (which is its own
    // `.overlay(alignment: .bottom)`). Two bottom overlays previously stacked, so this one
    // sat on top of the controls and ate their taps.
    @ViewBuilder private var multiDisplayBar: some View {
        if displayLayoutViewModel.displays.count > 1
            && sessionCoordinator.negotiatedCapabilities?.supportsMultiDisplay == true
            && !isDeckOpen
            && !isFullScreenTrackpadOnly
            && !pictureInPicture.isActive
            && sessionCoordinator.hostLockState != .lockedOrLoginWindow
            && fold?.isHalfOpen != true {
            VStack(spacing: 8) {
                Button(action: toggleMultiDisplay) {
                    Label(multiActive ? "Showing All Displays" : "Show All Displays",
                          systemImage: multiActive ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                if multiActive {
                    MultiDisplayThumbnailStrip(multi: multiDisplay, onFocus: focusDisplay)
                }
            }
            .opacity(isControlsHidden ? 0 : 1)
            .allowsHitTesting(!isControlsHidden)
        }
    }

    private var activeVideoRenderer: VideoRendererViewModel {
        multiActive ? (multiDisplay.focusedRenderer ?? rendererVM) : rendererVM
    }

    private var currentPrimaryDisplayID: String? {
        displayLayoutViewModel.hostSelectedDisplayID
            ?? displayLayoutViewModel.primaryDisplay?.id
            ?? displayLayoutViewModel.displays.first?.id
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
        interactionVM.focusedDisplayOverride = nil
        interactionVM.refreshMapping()
        if lastVideoViewSize.width > 0, let rect = interactionVM.cursorContentRect {
            cursorModel.setSurface(size: lastVideoViewSize, contentRect: rect)
        }
        if notifyHost, hadMulti, let primary = currentPrimaryDisplayID {
            sessionCoordinator.setStreamedDisplays([primary])
        }
    }

    private func toggleMultiDisplay() {
        let displays = displayLayoutViewModel.displays
        guard displays.count > 1,
              sessionCoordinator.negotiatedCapabilities?.supportsMultiDisplay == true,
              currentPrimaryDisplayID != nil else { return }
        if multiActive {
            exitMultiDisplay(notifyHost: true)
        } else {
            let ordered = multiDisplayOrdered(from: displays)
            sessionCoordinator.setStreamedDisplays(ordered.map(\.id))
            multiDisplay.setActive(count: ordered.count, labels: multiDisplayLabels(for: ordered))
            multiActive = true
        }
    }

    private func focusDisplay(_ wireID: UInt8) {
        multiDisplay.focus(wireID)
        let ordered = multiDisplayOrdered(from: displayLayoutViewModel.displays)
        interactionVM.focusedDisplayOverride = wireID == 0 || Int(wireID) >= ordered.count
            ? nil : ordered[Int(wireID)]
        if lastVideoViewSize.width > 0, let rect = interactionVM.cursorContentRect {
            cursorModel.setSurface(size: lastVideoViewSize, contentRect: rect)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let resolvedFold = ControlFold.resolved(hingeFold: fold, in: proxy)
            Group {
                if let resolvedFold, resolvedFold.isHalfOpen {
                    deckStreamContent(viewSize: proxy.size, fold: resolvedFold)
                } else {
                    classicStreamContent(viewSize: proxy.size, safeAreaInsets: proxy.safeAreaInsets, fold: resolvedFold)
                }
            }
#if canImport(UIKit) && !os(macOS)
            .background {
                ControlHingeReader(fold: $fold)
                ControlSafeAreaInsetsReader(insets: $deviceSafeAreaInsets)
            }
#endif
            .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: resolvedFold?.isHalfOpen)
            .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: resolvedFold?.isVertical)
            .onChange(of: resolvedFold?.isHalfOpen) { wasHalfOpen, halfOpen in
                if halfOpen == true {
                    deckLearned = true
                    duoDeckMode = .trackpad
                } else if wasHalfOpen == true && resolvedFold == nil {
                    // Folded shut onto the Duo cover screen: dismiss floating deck and reset zoom
                    // so the Mac desktop fills the compact cover screen cleanly.
                    activeDeckMode = nil
                    deckDragOffset = 0
                    viewportZoom = 1.0
                    viewportOffset = .zero
                }
            }
            .overlay {
                if isFullScreenTrackpadOnly && effectiveSessionMode != .viewOnly {
                    ControlFullScreenTrackpadOverlay(
                        macName: sessionCoordinator.connectedHostName ?? "Mac",
                        sensitivity: bluetoothInput.mouseSensitivity,
                        appliesFullAcceleration: false,
                        onMoveDelta: { dx, dy in
                            interactionVM.sendRelativePointerMove(deltaX: dx, deltaY: dy)
                            updateLocalCursorRelative(dx: dx, dy: dy)
                        },
                        onLeftClick: { interactionVM.sendPointerButton(.left, action: .click) },
                        onDoubleClick: { interactionVM.sendPointerButton(.left, action: .doubleClick) },
                        onRightClick: { interactionVM.sendPointerButton(.right, action: .click) },
                        onMiddleClick: { interactionVM.sendPointerButton(.middle, action: .click) },
                        onScroll: { dx, dy in interactionVM.sendScrollInput(deltaX: dx * 2.0, deltaY: dy * 2.0) },
                        onDragStart: { interactionVM.sendPointerButton(.left, action: .down) },
                        onDragEnd: { interactionVM.sendPointerButton(.left, action: .up) },
                        onThreeFingerSwipe: { direction in
                            AppHaptics.selection()
                            let keyCode: UInt16 = switch direction {
                            case .up: 126
                            case .down: 125
                            case .left: 124
                            case .right: 123
                            default: 126
                            }
                            interactionVM.sendKey(keyCode: keyCode, action: .down, modifiers: [.control])
                            interactionVM.sendKey(keyCode: keyCode, action: .up, modifiers: [.control])
                        },
                        onDismiss: {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                                isFullScreenTrackpadOnly = false
                            }
                        }
                    )
                    .transition(.opacity)
                }
            }
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    // Mac switching lives in More › Switch Mac. A floating pill here sat
                    // over the Mac's menu bar and swallowed clicks on the top of the screen.
                    multiDisplayBar
                    if isSimulatorTouchMode && !isFullScreenTrackpadOnly {
                        Button {
                            AppHaptics.selection()
                            isSimulatorTouchMode = false
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "hand.draw.fill").font(.caption2.weight(.semibold))
                                Text("SIMULATOR TOUCH · TAP TO EXIT")
                                    .font(.caption2.weight(.bold).monospaced())
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(ControlDesign.primary.opacity(0.92), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    fileTransferBanner
#if os(iOS)
                    if dictation.isRecording {
                        dictationBanner
                    }
#endif
                    if !screenshotStatus.isEmpty {
                        Text(screenshotStatus)
                            .font(.footnote.weight(.medium))
                            .foregroundColor(ControlDesign.chrome)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Capsule().fill(ControlDesign.chromeGround(0.72)))
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.top, max(deviceSafeAreaInsets.top, proxy.safeAreaInsets.top, 12) + 8)
            }
            .overlay {
                if isFileDropTargeted && effectiveSessionMode != .viewOnly {
                    ZStack {
                        ControlDesign.chromeGround(0.55).ignoresSafeArea()
                        VStack(spacing: 12) {
                            Image(systemName: "arrow.up.doc.fill")
                                .font(.system(size: 40, weight: .light))
                                .foregroundStyle(ControlDesign.primary)
                            Text("Drop to send to \(sessionCoordinator.connectedHostName ?? "Mac")")
                                .font(.headline)
                                .foregroundStyle(ControlDesign.chrome)
                        }
                        .fontDesign(.default)
                        .padding(28)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .strokeBorder(ControlDesign.primary, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                        }
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .overlay { reconnectingOverlay }
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: sessionCoordinator.isRecoveringTransport)
            .dropDestination(for: URL.self) { urls, _ in
                guard effectiveSessionMode != .viewOnly, let first = urls.first else { return false }
                AppHaptics.selection()
                if urls.count > 1 {
                    showTransientStatus(String(localized: "Sending first file (one file at a time)"))
                }
                fileTransfer.sendFile(url: first)
                return true
            } isTargeted: { targeted in
                isFileDropTargeted = targeted
            }
            .onDisappear {
                let connected = sessionCoordinator.phase == .receiving || sessionCoordinator.phase == .waitingForMedia
                exitMultiDisplay(notifyHost: connected)
            }
            .onAppear {
                lastVideoViewSize = proxy.size
                if restoresDesktop, let displayID = restoreDisplayID ?? currentPrimaryDisplayID {
                    requestDesktopReturn(to: displayID)
                }
                interactionVM.updateViewSize(DesktopSize(width: proxy.size.width, height: proxy.size.height))
                if let rect = interactionVM.cursorContentRect {
                    cursorModel.setSurface(size: proxy.size, contentRect: rect)
                }
            }
            .onChangeCompat(of: proxy.size) { newSize in
                lastVideoViewSize = newSize
                interactionVM.updateViewSize(DesktopSize(width: newSize.width, height: newSize.height))
                if let rect = interactionVM.cursorContentRect {
                    cursorModel.setSurface(size: newSize, contentRect: rect)
                }
                // A rotation changes the fitted-video box, invalidating any pan/zoom offset that was
                // clamped against the old dimensions. Reset both zoom models so the picture
                // re-centers cleanly rather than rendering off-center until the user pinches again.
                resetModernZoom()
                viewportOffset = clampedViewportOffset(viewportOffset, zoom: viewportZoom, in: newSize)
                // A rotation flips the layout branch (and, with the modern theme, the video view's
                // identity), which dismantles the AVSampleBufferDisplayLayer and starts it empty.
                // The video channel is unreliable/unordered, so without nudging the host we'd show
                // black until the next natural keyframe. Request one proactively while streaming.
                if sessionCoordinator.phase == .receiving {
                    sessionCoordinator.requestKeyframeRefresh(reason: "orientation change")
                }
            }
            // The input mapping was only rebuilt on a size change, so after switching
            // displays taps kept going to the previous one until the phone was rotated,
            // and a layout that arrived after this view appeared left input off.
            .onChangeCompat(of: displayLayoutViewModel.selectedDisplayID) { _ in
                viewportZoom = 1.0
                viewportOffset = .zero
                resetModernZoom()
                interactionVM.refreshMapping()
                if let rect = interactionVM.cursorContentRect {
                    cursorModel.setSurface(size: proxy.size, contentRect: rect)
                }
            }
            .onChangeCompat(of: displayLayoutViewModel.streamConfiguration) { _ in
                interactionVM.refreshMapping()
                if let rect = interactionVM.cursorContentRect {
                    cursorModel.setSurface(size: proxy.size, contentRect: rect)
                }
            }
            .onChangeCompat(of: displayLayoutViewModel.layout) { _ in
                if multiActive {
                    let displays = displayLayoutViewModel.displays
                    if displays.count <= 1 {
                        exitMultiDisplay(notifyHost: true)
                    } else {
                        let ordered = multiDisplayOrdered(from: displays)
                        multiDisplay.setActive(count: ordered.count, labels: multiDisplayLabels(for: ordered))
                        let wireID = multiDisplay.focusedWireID
                        interactionVM.focusedDisplayOverride = wireID == 0 || Int(wireID) >= ordered.count
                            ? nil : ordered[Int(wireID)]
                    }
                }
                interactionVM.refreshMapping()
                if let rect = interactionVM.cursorContentRect {
                    cursorModel.setSurface(size: proxy.size, contentRect: rect)
                }
            }
            .onChangeCompat(of: displayLayoutViewModel.switchFailureReason) { reason in
                guard let reason, !reason.isEmpty else { return }
                showTransientStatus(reason)
                displayLayoutViewModel.clearSwitchFailure()
            }
        }
        .task {
            rendererVM.onNeedsKeyframe = { [weak sessionCoordinator = sessionCoordinator] in
                sessionCoordinator?.requestKeyframeRefresh(reason: "decode error")
            }
            multiDisplay.onNeedsKeyframe = { [weak sessionCoordinator = sessionCoordinator] in
                sessionCoordinator?.requestKeyframeRefresh(reason: "secondary display keyframe")
            }
            if !rendererVM.isReceiving {
                rendererVM.startReceiving()
            }
            interactionVM.sessionID = sessionCoordinator.activeSessionID
            interactionVM.sessionMode = effectiveSessionMode
#if os(iOS)
            interactionVM.pointerSensitivity = bluetoothInput.mouseSensitivity * trackpadSpeed.multiplier
#else
            interactionVM.pointerSensitivity = bluetoothInput.mouseSensitivity
#endif
            interactionVM.updateForConnectionState(sessionCoordinator.phase == .receiving ? .connected : .disconnected)
            bluetoothInput.sink = interactionVM
            bluetoothInput.startObserving()
#if os(iOS)
            dictation.onText = { [weak interactionVM = interactionVM] text in
                guard effectiveSessionMode != .viewOnly else { return }
                interactionVM?.sendText(text)
                showTransientStatus(String(localized: "Typed dictated text"), duration: 2.2)
            }
#endif
            audioRenderer.start()
            sessionCoordinator.onAudioFrame = { [weak audioRenderer = audioRenderer] msg in audioRenderer?.receive(msg) }
            pictureInPicture.onPauseStateChanged = { [weak rendererVM = rendererVM, weak audioRenderer = audioRenderer] paused in
                rendererVM?.isPresentationPaused = paused
                if paused {
                    if audioMutedBeforePiPPause == nil {
                        audioMutedBeforePiPPause = audioRenderer?.isMuted ?? false
                    }
                    audioRenderer?.isMuted = true
                } else if let priorMute = audioMutedBeforePiPPause {
                    audioRenderer?.isMuted = priorMute
                    audioMutedBeforePiPPause = nil
                }
            }
            if let sessionID = sessionCoordinator.activeSessionID {
                terminalSession.activate(sessionID: sessionID, send: { [weak sessionCoordinator = sessionCoordinator] env in
                    try sessionCoordinator?.sendTerminalEnvelope(env)
                })
                clipboardSync.activate(sessionID: sessionID, send: { [weak sessionCoordinator = sessionCoordinator] env in
                    sessionCoordinator?.sendClipboardEnvelope(env)
                })
            }
            fileTransfer.startObserving()
            sessionCoordinator.onTerminalReady = { [weak terminalSession = terminalSession] msg in terminalSession?.receiveReady(msg) }
            sessionCoordinator.onTerminalOutput = { [weak terminalSession = terminalSession] msg in terminalSession?.receiveOutput(msg) }
            sessionCoordinator.onTerminalClose = { [weak terminalSession = terminalSession] msg in terminalSession?.receiveClose(msg) }
            sessionCoordinator.onClipboardSync = { [weak clipboardSync = clipboardSync] msg in clipboardSync?.receive(msg) }
            for await state in environment.webRTCSessionManager.connectionStateUpdates() {
                interactionVM.updateForConnectionState(state)
            }
        }
        .onChangeCompat(of: sessionCoordinator.hostLockState) { newState in
            if newState == .unlockedActiveSession {
                unlockWatchdogTask?.cancel()
                unlockWatchdogTask = nil
                pendingUnlockPasswordToSave = nil
                unlockPasswordText = ""
                isUnlockSubmitting = false
                unlockDidNotTake = false
                unlockAuthError = nil
                showsManualUnlockField = false
                didAutoPromptBiometricUnlock = false
            }
        }
        .onChangeCompat(of: sessionCoordinator.activeSessionID) { sessionID in
            interactionVM.sessionID = sessionID
            if let sessionID {
                terminalSession.activate(sessionID: sessionID, send: { [weak sessionCoordinator = sessionCoordinator] env in
                    try sessionCoordinator?.sendTerminalEnvelope(env)
                })
                clipboardSync.activate(sessionID: sessionID, send: { [weak sessionCoordinator = sessionCoordinator] env in
                    sessionCoordinator?.sendClipboardEnvelope(env)
                })
            } else {
                terminalSession.deactivate()
                clipboardSync.deactivate()
            }
        }
        .onChangeCompat(of: sessionCoordinator.sessionMode) { _ in
            interactionVM.sessionMode = effectiveSessionMode
            if effectiveSessionMode == .viewOnly {
                activeDeckMode = nil
                deckDragOffset = 0
                isFullScreenTrackpadOnly = false
                isSimulatorTouchMode = false
                #if os(iOS)
                if dictation.isRecording { dictation.cancel() }
                #endif
            }
        }
        .onChangeCompat(of: environment.prefersViewOnly) { _ in
            interactionVM.sessionMode = effectiveSessionMode
            if effectiveSessionMode == .viewOnly {
                activeDeckMode = nil
                deckDragOffset = 0
                isFullScreenTrackpadOnly = false
                isSimulatorTouchMode = false
                #if os(iOS)
                if dictation.isRecording { dictation.cancel() }
                #endif
            }
        }
        .onChangeCompat(of: bluetoothInput.mouseSensitivity) { newValue in
#if os(iOS)
            interactionVM.pointerSensitivity = newValue * trackpadSpeed.multiplier
#else
            interactionVM.pointerSensitivity = newValue
#endif
        }
#if os(iOS)
        .onChange(of: trackpadSpeed) { _, speed in
            interactionVM.pointerSensitivity = bluetoothInput.mouseSensitivity * speed.multiplier
        }
#endif
        .onChangeCompat(of: rendererVM.frameSize) { frameSize in
            // New frame arriving after a display switch — clear the
            // `isSwitchingDisplay` flag so the switcher button re-enables.
            guard let frameSize else { return }
            displayLayoutViewModel.noteFirstFrameAfterSwitch()
            if !multiActive || multiDisplay.focusedWireID == 0 {
                displayLayoutViewModel.reconcileStreamFrameSize(frameSize)
            }
            pictureInPicture.notifyPlaybackStateChanged()
        }
        .onChangeCompat(of: rendererVM.hasDecodedFrame) { _ in
            pictureInPicture.notifyPlaybackStateChanged()
        }
        .onChange(of: pictureInPicture.isActive) { _, active in
            if active {
                activeDeckMode = nil
                deckDragOffset = 0
                if viewportZoom > 1.01 || viewportOffset != .zero {
                    viewportZoom = 1.0
                    viewportOffset = .zero
                }
                if multiActive {
                    wasMultiActiveBeforePiP = true
                    exitMultiDisplay(notifyHost: true)
                }
            } else if wasMultiActiveBeforePiP {
                wasMultiActiveBeforePiP = false
                if displayLayoutViewModel.displays.count > 1,
                   sessionCoordinator.negotiatedCapabilities?.supportsMultiDisplay == true {
                    toggleMultiDisplay()
                }
            }
        }
        .onChange(of: pictureInPicture.lastErrorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            showTransientStatus(message)
            pictureInPicture.lastErrorMessage = nil
        }
#if os(iOS)
        .onChange(of: dictation.errorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            showTransientStatus(message)
        }
#endif
        .onDisappear {
            activeDeckMode = nil
#if os(iOS)
            if dictation.isRecording { dictation.cancel() }
#endif
            isStatsVisible = true
            isControlsHidden = false
            bluetoothInput.stopObserving()
            audioRenderer.stop()
            sessionCoordinator.onAudioFrame = nil
            if !pictureInPicture.isActive && !pictureInPicture.isStarting {
                rendererVM.isPresentationPaused = false
            }
            if let priorMute = audioMutedBeforePiPPause {
                audioRenderer.isMuted = priorMute
                audioMutedBeforePiPPause = nil
            }
            // Keep remote PTYs detached (persistent-sessions contract) while the session itself stays alive.
            if sessionCoordinator.phase == .receiving || sessionCoordinator.activeSessionID != nil {
                terminalSession.suspendForReattach()
            } else {
                terminalSession.deactivate()
            }
            clipboardSync.deactivate()
            unlockWatchdogTask?.cancel()
            unlockWatchdogTask = nil
            transferAutoDismissTask?.cancel()
            transferAutoDismissTask = nil
            fileTransfer.stopObserving()
            sessionCoordinator.onTerminalOutput = nil
            sessionCoordinator.onTerminalReady = nil
            sessionCoordinator.onTerminalClose = nil
            sessionCoordinator.onClipboardSync = nil
        }
        .onChange(of: shouldPauseBluetoothKeyboard) { _, paused in
            bluetoothInput.sink = paused ? nil : interactionVM
        }
        .prFullscreenCompat(isPresented: $isTerminalModePresented) {
            TerminalModeView(session: terminalSession)
        }
        .sheet(isPresented: $showScreenAITools) {
            ScreenAIToolsView(
                frameProvider: { activeVideoRenderer.latestPixelBuffer },
                onSendText: { interactionVM.sendText($0) },
                onSendKey: { keyCode in
                    interactionVM.sendKey(keyCode: keyCode, action: .down)
                    interactionVM.sendKey(keyCode: keyCode, action: .up)
                }
            )
        }
        .sheet(isPresented: $showsControlsHelp) {
            ControlSessionControlsSheet(
                isViewOnly: effectiveSessionMode == .viewOnly,
                isDeckMode: fold?.isHalfOpen == true,
                onOpenFullGuide: {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        showsFullGuide = true
                    }
                }
            )
        }
        .sheet(isPresented: $showsFullGuide) {
            ControlGuideView(initialTopic: .controls)
                .preferredColorScheme(isPaper ? .light : .dark)
                .controlPresentationSizing(.page)
        }
        .fileImporter(
            isPresented: $fileTransfer.isImporterPresented,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let first = urls.first {
                fileTransfer.sendFile(url: first)
            }
        }
#if canImport(PhotosUI) && os(iOS)
        .photosPicker(
            isPresented: $isPhotoPickerPresented,
            selection: $selectedPhotoItem,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let item = newItem else { return }
            selectedPhotoItem = nil
            Task { @MainActor in
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        showTransientStatus(String(localized: "Couldn’t load the selected photo or video."))
                        return
                    }
                    let contentType = item.supportedContentTypes.first
                    let isVideo = contentType?.conforms(to: .movie) == true || contentType?.conforms(to: .video) == true
                    let ext = contentType?.preferredFilenameExtension ?? (isVideo ? "mov" : "jpg")
                    let stamp = Self.mediaTimestampFormatter.string(from: Date())
                    let prefix = isVideo ? "Video" : "Photo"
                    fileTransfer.sendData(data, fileName: "\(prefix)-\(stamp).\(ext)")
                } catch {
                    showTransientStatus(String(localized: "Couldn’t load the selected media."))
                }
            }
        }
#endif
        .onChange(of: fileTransfer.lastMessage) { _, message in
            guard let message, !message.isEmpty,
                  fileTransfer.activeTransfer == nil,
                  fileTransfer.incomingPrompt == nil else { return }
            showTransientStatus(message)
            fileTransfer.acknowledgeLastMessage()
        }
        .onChange(of: fileTransfer.activeTransfer?.status) { _, status in
            transferAutoDismissTask?.cancel()
            transferAutoDismissTask = nil
            guard case .completed = status, fileTransfer.pendingReceivedFile == nil else { return }
            transferAutoDismissTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(3.5))
                guard !Task.isCancelled else { return }
                if fileTransfer.pendingReceivedFile == nil,
                   case .completed = fileTransfer.activeTransfer?.status {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        fileTransfer.dismissTransfer()
                    }
                }
            }
        }
#if canImport(UIKit)
        .sheet(isPresented: $fileTransfer.isReceivedFileSavePresented) {
            if let pending = fileTransfer.pendingReceivedFile {
                ReceivedFileSaveSheet(fileURL: pending.url) { result in
                    fileTransfer.handleReceivedFileSaveResult(result)
                }
            }
        }
#endif
#if canImport(UIKit) && !os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                isSystemKeyboardVisible = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                isSystemKeyboardVisible = false
            }
        }
#endif
    }

    /// Over the last frame while a dropped connection reopens: says what is happening, keeps
    /// touches from going nowhere, and always offers the way out.
    @ViewBuilder
    private var reconnectingOverlay: some View {
        if sessionCoordinator.isRecoveringTransport {
            ZStack {
                ControlDesign.chromeGround(0.6).ignoresSafeArea()
                VStack(spacing: 16) {
                    ProgressView().controlSize(.large).tint(ControlDesign.chrome)
                    VStack(spacing: 6) {
                        Text("Reconnecting to \(sessionCoordinator.connectedHostName ?? "Mac")")
                            .font(.headline)
                            .foregroundStyle(ControlDesign.chrome)
                        Text(sessionCoordinator.isNetworkPathSatisfied
                             ? "The connection dropped. Your Mac keeps working while this reconnects."
                             : "This device is offline. The session resumes when the network returns.")
                            .font(.subheadline)
                            .foregroundStyle(ControlDesign.chrome.opacity(0.75))
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                    Button(action: onClose) {
                        Text("Stop and go back")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ControlDesign.chrome)
                            .padding(.horizontal, 20)
                            .frame(minHeight: ControlDesign.minTouchTarget)
                            .background(ControlDesign.chrome.opacity(0.12), in: Capsule())
                            .overlay { Capsule().strokeBorder(ControlDesign.chrome.opacity(0.16), lineWidth: 0.6) }
                    }
                    .buttonStyle(ControlPressStyle())
                }
                .fontDesign(.default)
                .padding(24)
                .frame(maxWidth: 344)
            }
            .contentShape(Rectangle())
            .accessibilityAddTraits(.isModal)
            .transition(.opacity)
        }
    }

    private var shouldPauseBluetoothKeyboard: Bool {
        sessionCoordinator.isRecoveringTransport ||
        activeDeckMode == .systemKeyboard
            || duoDeckMode == .systemKeyboard
            || isTerminalModePresented
            || showScreenAITools
            || isBluetoothStatusPresented
            || showsControlsHelp
            || showsFullGuide
            || pictureInPicture.isActive
            || sessionCoordinator.hostLockState == .lockedOrLoginWindow
    }

    /// The modern theme now handles BOTH orientations (a dedicated landscape layout lives in
    /// `modernLandscapeChrome`); only the theme preference gates it. Keeping rotation inside the
    /// modern path — rather than swapping to the classic layout in landscape — also avoids a harder
    /// view-identity swap of the video layer on every rotation.
    private func usesModernTheme(_ viewSize: CGSize) -> Bool {
        streamingUITheme == "modern"
    }

    /// True hardware safe-area insets of this view's own window, reported by
    /// `MirrorSafeAreaInsetsReader` and updated each time they change (a foldable switching
    /// panels, a rotation, a resize).
    ///
    /// This view is presented with `.ignoresSafeArea()` so the classic path can run the video
    /// edge-to-edge — which means the body's `GeometryReader` reports `safeAreaInsets == .zero`.
    /// The modern chrome still has to clear the Dynamic Island and the home indicator, so it reads
    /// the real insets here instead of trusting the zeroed proxy values.
    @State private var deviceSafeAreaInsets = EdgeInsets()

    // MARK: - Classic content (with unified docked Mac Keyboard ↔ Trackpad deck)

    private func updateVideoGeometry(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        lastVideoViewSize = size
        interactionVM.updateViewSize(DesktopSize(width: size.width, height: size.height))
        if let rect = interactionVM.cursorContentRect {
            cursorModel.setSurface(size: size, contentRect: rect)
        }
    }

    /// The iPhone keyboard shrinks the view by about 300 pt, which alone must not read as landscape.
    private func heightWithoutKeyboard(_ viewSize: CGSize) -> CGFloat {
        viewSize.height + (isSystemKeyboardVisible ? 300 : 0)
    }

    private func isCompactHeight(_ viewSize: CGSize) -> Bool {
        heightWithoutKeyboard(viewSize) < 520
    }

    private func portraitDeckGeometry(
        viewSize: CGSize,
        effectiveTop: CGFloat,
        effectiveBottom: CGFloat,
        canShowDeck: Bool
    ) -> (trackpadWellHeight: CGFloat?, desktopOffsetY: CGFloat, desktopScale: CGFloat) {
        let isPortrait = heightWithoutKeyboard(viewSize) >= viewSize.width
        guard canShowDeck,
              let mode = activeDeckMode
        else {
            return (nil, 0, 1.0)
        }
        guard isPortrait else {
            // Wide screens: the picture gives up just the composer bar's height (54).
            guard mode == .systemKeyboard, !(interactionVM.displayMode == .fillScreen) else { return (nil, 0, 1.0) }
            let barHeight = 54 + (isSystemKeyboardVisible ? 0 : effectiveBottom)
            return (nil, -barHeight / 2, max(viewSize.height - barHeight, 1) / max(viewSize.height, 1))
        }

        let aspect: CGFloat = {
            if let fs = activeVideoRenderer.frameSize, fs.width > 0, fs.height > 0 {
                return min(max(CGFloat(fs.height) / CGFloat(fs.width), 0.35), 2.5)
            }
            return 10.0 / 16.0
        }()
        let fittedH = min(viewSize.height, viewSize.width * aspect)
        let bottomPad: CGFloat = (mode == .systemKeyboard && isSystemKeyboardVisible)
            ? 4
            : max(effectiveBottom, 8)
        let topClearance = max(effectiveTop, 16) + 52

        let availableBelowDesktop = viewSize.height - bottomPad - (topClearance + fittedH + 14)
        let adaptiveTrackpadWell = min(max(210, availableBelowDesktop - 86), 320)
        if interactionVM.displayMode == .fillScreen {
            // Fill Screen intentionally crops edge-to-edge; keep full-bleed scale & framing.
            return (mode == .systemKeyboard ? nil : adaptiveTrackpadWell, 0, 1.0)
        }
        let deckTotalH = ControlInputDeckView<EmptyView>.estimatedSheetHeight(
            mode: mode,
            isCompactHeight: isCompactHeight(viewSize),
            preferredTrackpadHeight: adaptiveTrackpadWell
        )

        let deckTopY = viewSize.height - bottomPad - deckTotalH
        // The bar's spare room (for its key row) goes to the picture when the picture is short of space.
        let roomAboveDeck = deckTopY - 10 - topClearance
        let spareRoom: CGFloat = mode == .systemKeyboard && fittedH > roomAboveDeck ? 50 : 0
        let availableAboveDeck = max(roomAboveDeck + spareRoom, 140)
        let openScale = min(1.0, availableAboveDeck / max(fittedH, 1))
        let scaledH = fittedH * openScale

        let desiredCenterY = (deckTopY - 10) - scaledH / 2
        let minCenterY = topClearance + scaledH / 2
        let targetCenterY = openScale < 0.999
            ? (topClearance + availableAboveDeck / 2)
            : max(minCenterY, desiredCenterY)
        let openOffsetY = targetCenterY - (viewSize.height / 2)

        let dragProgress = min(max(deckDragOffset / max(deckTotalH, 120), 0), 1)
        let liveOffsetY = openOffsetY * (1 - dragProgress)
        let liveScale = openScale + (1.0 - openScale) * dragProgress
        return (mode == .systemKeyboard ? nil : adaptiveTrackpadWell, liveOffsetY, liveScale)
    }

    @ViewBuilder
    private func classicStreamContent(viewSize: CGSize, safeAreaInsets: EdgeInsets, fold: ControlFold?) -> some View {
        let effectiveTop = max(safeAreaInsets.top, deviceSafeAreaInsets.top)
        let effectiveBottom = max(safeAreaInsets.bottom, deviceSafeAreaInsets.bottom)
        let effectiveLeading = max(safeAreaInsets.leading, deviceSafeAreaInsets.leading)
        let effectiveTrailing = max(safeAreaInsets.trailing, deviceSafeAreaInsets.trailing)
        let canShowDeck = effectiveSessionMode != .viewOnly
            && sessionCoordinator.hostLockState != .lockedOrLoginWindow
            && !pictureInPicture.isActive
        let isDeckVisible = canShowDeck && activeDeckMode != nil
        let deckMetrics = portraitDeckGeometry(
            viewSize: viewSize,
            effectiveTop: effectiveTop,
            effectiveBottom: effectiveBottom,
            canShowDeck: canShowDeck
        )

#if canImport(UIKit) && !os(macOS)
        // Single permanently mounted ZStack: videoLayer NEVER changes structural identity when
        // opening, switching, dragging, or dismissing the input deck — zero video flutter.
        ZStack {
            ControlSessionGround()

            videoLayer(viewSize: viewSize)
                .scaleEffect(deckMetrics.desktopScale, anchor: .center)
                .offset(y: deckMetrics.desktopOffsetY)
                .animation(
                    (reduceMotion || deckDragOffset > 0.5) ? nil : .spring(response: 0.34, dampingFraction: 0.90),
                    value: deckMetrics.desktopOffsetY
                )
                .animation(
                    (reduceMotion || deckDragOffset > 0.5) ? nil : .spring(response: 0.34, dampingFraction: 0.90),
                    value: deckMetrics.desktopScale
                )
                .onAppear { updateVideoGeometry(viewSize) }
                .onChangeCompat(of: viewSize) { updateVideoGeometry($0) }

            if sessionCoordinator.hostLockState == .lockedOrLoginWindow {
                hostLockedOverlay
            }
        }
        .defersSystemGestures(on: .bottom)
        .overlay(alignment: .top) {
            if isDeckVisible && !isControlsHidden {
                HStack(spacing: 8) {
                    Button {
                        AppHaptics.selection()
                        (onMinimize ?? onClose)()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.caption.weight(.bold))
                            Text(onMinimize != nil ? "Macs" : "End")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(ControlDesign.endInk)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .background(ControlDesign.endFill, in: Capsule())
                        .background(ControlDesign.chromeGround(0.55), in: Capsule())
                        .overlay { Capsule().strokeBorder(isPaper ? ControlDesign.endInk : ControlDesign.chrome.opacity(0.16), lineWidth: isPaper ? 1 : 0.6) }
                        .controlHitTarget()
                    }
                    .buttonStyle(ControlPressStyle())
                    .accessibilityLabel(onMinimize != nil ? "Back to Macs" : "Disconnect")

                    Spacer(minLength: 8)

                    mirrorMoreMenu {
                        Image(systemName: "ellipsis")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ControlDesign.chrome)
                            .frame(width: 34, height: 34)
                            .background(ControlDesign.chromeGround(0.52), in: Circle())
                            .controlGlass(radius: 17, interactive: true, emphasis: .control)
                            .controlHitTarget()
                    }
                    .accessibilityLabel("More options")
                }
                .environment(\.colorScheme, isPaper ? .light : .dark)
                .padding(.top, max(effectiveTop, 12) + 6)
                .padding(.leading, max(effectiveLeading, 14))
                .padding(.trailing, max(effectiveTrailing, 14))
                .transition(.opacity)
            }
        }
        .overlay(alignment: fold?.isVertical == true ? .bottomTrailing : .bottom) {
            if !isDeckVisible
                && !annotationStore.isVisible
                && sessionCoordinator.hostLockState != .lockedOrLoginWindow {
                if let fold, fold.isVertical {
                    // Open flat like a book: the controls stay on the right page, off the crease.
                    fullscreenBottomChrome(bottomInset: effectiveBottom, leadingInset: 0, trailingInset: effectiveTrailing)
                        .frame(width: max(viewSize.width - fold.secondaryStart - effectiveTrailing, 0))
                        .padding(.trailing, effectiveTrailing)
                } else {
                    fullscreenBottomChrome(bottomInset: effectiveBottom, leadingInset: effectiveLeading, trailingInset: effectiveTrailing)
                }
            }
        }
        .overlay(alignment: fold?.isVertical == true ? .bottomTrailing : .bottom) {
            if canShowDeck, let deckBinding = activeDeckBinding {
                let isFlatBook = fold?.isVertical == true
                let deckMaxWidth: CGFloat = isFlatBook
                    ? min(560, max(viewSize.width - (fold?.secondaryStart ?? 0) - effectiveTrailing - 16, 300))
                    : 560
                let maxLandscapeHeight: CGFloat? = isCompactHeight(viewSize) ? viewSize.height * 0.64 : nil
                // The composer bar spans the whole keyboard; only its contents keep clear of the edges.
                let isBar = activeDeckMode == .systemKeyboard
                let isUpright = heightWithoutKeyboard(viewSize) >= viewSize.width
                let barInsets = EdgeInsets(
                    top: 0,
                    leading: isUpright ? 0 : effectiveLeading,
                    bottom: isSystemKeyboardVisible ? 0 : effectiveBottom,
                    trailing: isUpright ? 0 : effectiveTrailing
                )
                mirrorInputDeck(
                    style: .sheet,
                    mode: deckBinding,
                    isCompactHeight: isCompactHeight(viewSize),
                    composerBarInsets: barInsets,
                    maxSheetHeight: maxLandscapeHeight,
                    preferredTrackpadHeight: deckMetrics.trackpadWellHeight
                )
                .frame(maxWidth: isBar ? .infinity : deckMaxWidth)
                .padding(.leading, isBar ? 0 : (isFlatBook ? 8 : max(effectiveLeading, 8)))
                .padding(.trailing, isBar ? 0 : max(effectiveTrailing, 8))
                .padding(.bottom, isBar ? 0 : max(effectiveBottom, 8))
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.90), value: isDeckVisible)
#else
        ZStack {
            ControlSessionGround()
            videoLayer(viewSize: viewSize)
            if sessionCoordinator.hostLockState == .lockedOrLoginWindow {
                hostLockedOverlay
            }
        }
        .overlay(alignment: .bottom) {
            if !isDeckOpen && !annotationStore.isVisible && sessionCoordinator.hostLockState != .lockedOrLoginWindow {
                fullscreenBottomChrome(bottomInset: effectiveBottom)
            }
        }
        .overlay(alignment: .bottom) {
            if isDeckOpen && sessionCoordinator.hostLockState != .lockedOrLoginWindow {
                KeyboardOverlayView(
                    interactionVM: interactionVM,
                    onDismiss: { activeDeckMode = nil }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, keyboardOverlayBottomPad)
            }
        }
#endif
    }

    // MARK: - Half-folded Duo deck (Laptop & Book poses)

    /// A half-folded iPhone Duo is a mini MacBook: when turned horizontally into laptop pose
    /// (horizontal fold), the upper screen holds the Mac display and the entire lower screen
    /// becomes a trackpad with a 1-tap swap to the 5-row Mac hardware keyboard.
    @ViewBuilder
    private func deckStreamContent(viewSize: CGSize, fold: ControlFold) -> some View {
        let isVertical = fold.isVertical
        let primarySpan = max(fold.primaryEnd, 160)
        let secondarySpan = max((isVertical ? viewSize.width : viewSize.height) - fold.secondaryStart, 180)
        let layout = isVertical ? AnyLayout(HStackLayout(spacing: 0))
                                : AnyLayout(VStackLayout(spacing: 0))
        ZStack {
            ControlSessionGround()
            layout {
                deckVideo
                    .frame(
                        width: isVertical ? primarySpan : viewSize.width,
                        height: isVertical ? viewSize.height : primarySpan
                    )
                    .clipped()

                Spacer()
                    .frame(
                        width: isVertical ? fold.bandThickness : nil,
                        height: isVertical ? nil : fold.bandThickness
                    )

                deck
                    .padding(.top, isVertical ? max(deviceSafeAreaInsets.top, 10) : 6)
                    .padding(.leading, isVertical ? 8 : max(deviceSafeAreaInsets.leading, 10))
                    .padding(.trailing, max(deviceSafeAreaInsets.trailing, 10))
                    // The view already ends at the iPhone keyboard; its safe area would count it twice.
                    .padding(.bottom, isSystemKeyboardVisible ? 6 : max(deviceSafeAreaInsets.bottom, 10))
                    .frame(
                        width: isVertical ? secondarySpan : viewSize.width,
                        height: isVertical ? viewSize.height : secondarySpan
                    )
                    .background(isPaper ? Color.clear : Color(white: 0.06))
            }

            if sessionCoordinator.hostLockState == .lockedOrLoginWindow {
                hostLockedOverlay
            }
        }
        .environment(\.colorScheme, isPaper ? .light : .dark)
        .onAppear { deckLearned = true }
    }

    /// The Mac's screen on the far side of the deck. Built like the full-screen layer (the
    /// display layer letterboxes itself), with the local cursor the trackpad moves.
    private var deckVideo: some View {
        let host = rendererVM.frameSize.map {
            CGSize(width: max(CGFloat($0.width), 1), height: max(CGFloat($0.height), 1))
        } ?? CGSize(width: 16, height: 10)
        return GeometryReader { geo in
            let scale = min(geo.size.width / host.width, geo.size.height / host.height)
            let fitted = CGSize(width: host.width * scale, height: host.height * scale)
            let rect = CGRect(x: (geo.size.width - fitted.width) / 2, y: (geo.size.height - fitted.height) / 2,
                              width: fitted.width, height: fitted.height)
            VideoFrameRendererView(pixelBuffer: rendererVM.latestPixelBuffer, displayMode: .fitDisplay,
                                   renderer: rendererVM, pictureInPicture: pictureInPicture,
                                   letterbox: isPaper ? .clear : .black)
                .frame(width: geo.size.width, height: geo.size.height)
                .onAppear {
                    updateVideoGeometry(geo.size)
                    cursorModel.setSurface(size: geo.size, contentRect: rect)
                }
                .onChange(of: rect) { _, newRect in
                    updateVideoGeometry(geo.size)
                    cursorModel.setSurface(size: geo.size, contentRect: newRect)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(isPaper ? ControlPaper.ink : ControlDesign.chrome.opacity(0.1), lineWidth: 1)
                        .frame(width: fitted.width, height: fitted.height)
                }
                .overlay {
                    if usesLocalCursor && !pictureInPicture.isActive {
                        LocalCursorOverlay(cursor: cursorModel, contentZoom: 1,
                                           pointsPerDesktopPoint: interactionVM.cursorViewPointsPerDesktopPoint)
                    }
                }
                .overlay {
                    if pictureInPicture.isActive {
                        pictureInPicturePlaceholder
                    }
                }
        }
    }

    /// The near side of the Duo deck: stats when asked for, then the unified Trackpad ↔ Mac
    /// Keyboard deck filling the entire lower/trailing screen cleanly.
    private var deck: some View {
        VStack(spacing: 8) {
            if environment.showsStatsOverlay && isStatsVisible {
                HStack {
                    Spacer()
                    MirrorHUD(isDismissible: true, fps: statsVM.fpsText, latency: statsVM.latencyText,
                              bandwidth: statsVM.bitrateText, onClose: { isStatsVisible = false })
                }
            }
            if effectiveSessionMode == .viewOnly {
                deckViewOnlyNote
                if !annotationStore.isVisible {
                    chromePill
                }
            } else {
#if canImport(UIKit) && !os(macOS)
                mirrorInputDeck(
                    style: .duoPane,
                    mode: $duoDeckMode,
                    isCompactHeight: false
                )
                .allowsHitTesting(!pictureInPicture.isActive)
                .opacity(pictureInPicture.isActive ? 0.35 : 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
#else
                TrackpadSurfaceView(interactionVM: interactionVM, onRelativeMove: { dx, dy in
                    updateLocalCursorRelative(dx: dx, dy: dy)
                })
                chromePill
#endif
            }
        }
        .sheet(isPresented: $isBluetoothStatusPresented) {
            BluetoothInputStatusView(controller: bluetoothInput, onDismiss: { isBluetoothStatusPresented = false })
        }
    }

    private var deckViewOnlyNote: some View {
        VStack(spacing: 10) {
            Image(systemName: "eye")
                .font(.system(size: 26, weight: .medium))
            Text("View only").font(.headline)
            Text("This Mac takes no input from here. Open it flat for the biggest picture.")
                .font(.subheadline)
                .foregroundStyle(ControlDesign.chrome.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(ControlDesign.chrome)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(ControlDesign.chrome.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(ControlDesign.chrome.opacity(0.08)))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Modern theme (portrait trackpad layout)

    private static let modernAccent = ControlDesign.chrome
    private static let modernPanel = Color(white: 0.10)

    @ViewBuilder
    private func modernStreamContent(viewSize: CGSize, safeAreaInsets: EdgeInsets) -> some View {
        let isLandscape = viewSize.width > viewSize.height
        ZStack {
            ControlSessionGround()

            // Gestures mode: the video is the full-bleed, interactive layer (correct absolute
            // mapping) in BOTH orientations. Keep its taps from leaking through while the keyboard
            // overlay is up, and give the pinch-zoom the same interactive spring the classic dev
            // view uses — applied at this modern call site only, so the shared `videoLayer` stays
            // verbatim for the classic path.
            if modernInputMode == .gestures {
                videoLayer(viewSize: viewSize)
                    .allowsHitTesting(!isDeckOpen)
                    .animation(.interactiveSpring(response: 0.15, dampingFraction: 0.9), value: viewportZoom)
                    .animation(.interactiveSpring(response: 0.15, dampingFraction: 0.9), value: viewportOffset)
            }

            if isLandscape {
                modernLandscapeChrome(viewSize: viewSize, safeAreaInsets: safeAreaInsets)
            } else {
                modernPortraitChrome(viewSize: viewSize, safeAreaInsets: safeAreaInsets)
            }

            // Stats HUD parity with classic mode: the modern "More" menu Stats toggle previously
            // had no on-screen effect because the modern path never rendered MirrorHUD. Float it
            // top-trailing, below the top pill.
            if environment.showsStatsOverlay {
                VStack {
                    HStack {
                        Spacer()
                        MirrorHUD(
                            isDismissible: true,
                            fps: statsVM.fpsText,
                            latency: statsVM.latencyText,
                            bandwidth: statsVM.bitrateText,
                            onClose: { environment.showsStatsOverlay = false }
                        )
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, max(max(safeAreaInsets.top, deviceSafeAreaInsets.top), 12) + 70)
            }

            if sessionCoordinator.hostLockState == .lockedOrLoginWindow {
                hostLockedOverlay
            }
        }
        // The stream chrome reads as a dark "control deck" regardless of the system light/white mode.
        .environment(\.colorScheme, isPaper ? .light : .dark)
        .overlay(alignment: .bottom) {
            if isDeckOpen {
                KeyboardOverlayView(
                    interactionVM: interactionVM,
                    onDismiss: { activeDeckMode = nil }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, keyboardOverlayBottomPad)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isDeckOpen)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: modernInputMode)
    }

    /// Portrait modern layout: a vertical control deck — top pill, the display (an aspect-fit
    /// preview + trackpad in Pointer mode; the full-bleed `videoLayer` underneath in Gestures
    /// mode), then the bottom bar.
    @ViewBuilder
    private func modernPortraitChrome(viewSize: CGSize, safeAreaInsets: EdgeInsets) -> some View {
        VStack(spacing: 12) {
            modernTopPill()
                .padding(.horizontal, 14)
                .padding(.top, max(max(safeAreaInsets.top, deviceSafeAreaInsets.top), 12))

            if modernInputMode == .pointer {
                // Let the video own all the space between the pill and the trackpad. modernVideo()
                // now centers a correctly-fitted picture, so filling the region maximizes the
                // picture instead of stranding it in a half-height band with empty space above.
                modernVideo()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)

                if !isDeckOpen {
                    TrackpadSurfaceView(
                        interactionVM: interactionVM,
                        onRelativeMove: { dx, dy in
                            updateLocalCursorRelative(dx: dx, dy: dy)
                        })
                        .frame(height: modernTrackpadHeight(viewSize))
                        .padding(.horizontal, 14)
                        .transition(.opacity)
                }
            } else {
                Spacer(minLength: 0)
            }

            if !isDeckOpen {
                modernBottomBar()
                    .padding(.horizontal, 14)
                    .padding(.bottom, max(max(safeAreaInsets.bottom, deviceSafeAreaInsets.bottom), 10))
            }
        }
    }

    /// Dedicated landscape modern layout: the chrome floats over the display rather than stacking.
    /// Pointer mode shows the aspect-fit preview filling the screen with a floating trackpad panel
    /// in the bottom-trailing corner; Gestures mode uses the full-bleed `videoLayer` rendered behind
    /// this chrome. The leading-edge notch safe-area is respected for the floating controls.
    @ViewBuilder
    private func modernLandscapeChrome(viewSize: CGSize, safeAreaInsets: EdgeInsets) -> some View {
        let topPad = max(max(safeAreaInsets.top, deviceSafeAreaInsets.top), 8)
        let bottomPad = max(max(safeAreaInsets.bottom, deviceSafeAreaInsets.bottom), 10)
        let leadingPad = max(max(safeAreaInsets.leading, deviceSafeAreaInsets.leading), 16)
        let trailingPad = max(max(safeAreaInsets.trailing, deviceSafeAreaInsets.trailing), 16)
        ZStack {
            if modernInputMode == .pointer {
                // Fill the whole region (minus safe areas) and let the floating pill / bottom bar /
                // trackpad overlay it — modernVideo() centers the largest fitted picture, so this
                // yields a centered video with symmetric margins instead of the small upper-left
                // picture + big black field the fixed +60/+56 pixel pads produced.
                modernVideo()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, topPad)
                    .padding(.bottom, bottomPad)
                    .padding(.leading, leadingPad)
                    .padding(.trailing, trailingPad)
            }

            // Floating top pill (cleared from the top and the leading/trailing notch).
            VStack {
                modernTopPill()
                    .frame(maxWidth: 540)
                    .padding(.top, topPad)
                    .padding(.leading, leadingPad)
                    .padding(.trailing, trailingPad)
                Spacer()
            }

            // Floating trackpad panel (Pointer only), bottom-trailing, above the bottom bar.
            if modernInputMode == .pointer, !isDeckOpen {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        TrackpadSurfaceView(
                            interactionVM: interactionVM,
                            onRelativeMove: { dx, dy in
                                updateLocalCursorRelative(dx: dx, dy: dy)
                            })
                            .frame(width: min(viewSize.width * 0.42, 460),
                                   height: min(viewSize.height * 0.55, 230))
                            .padding(.trailing, trailingPad)
                            .padding(.bottom, bottomPad + 58)
                            .transition(.opacity)
                    }
                }
            }

            // Floating bottom bar.
            if !isDeckOpen {
                VStack {
                    Spacer()
                    modernBottomBar()
                        .frame(maxWidth: 540)
                        .padding(.leading, leadingPad)
                        .padding(.trailing, trailingPad)
                        .padding(.bottom, bottomPad)
                }
            }
        }
    }

    @ViewBuilder
    private func modernVideo() -> some View {
#if canImport(UIKit) && !os(macOS)
        GeometryReader { geo in
            // Size the video to the LARGEST rectangle of the host's aspect ratio that fits the box,
            // then center it. The old code aspect-fit the renderer and THEN forced a full-box
            // `.frame(geo.size)`, which re-inflated the layout footprint so every pixel of the box
            // outside the fitted picture rendered as black filler — the large empty space seen in
            // both orientations. Now the bordered picture hugs the real video and the only black is
            // the ZStack background behind it.
            let host = rendererVM.frameSize.map {
                CGSize(width: max(CGFloat($0.width), 1), height: max(CGFloat($0.height), 1))
            } ?? CGSize(width: 16, height: 10)
            let scale = min(geo.size.width / host.width, geo.size.height / host.height)
            let fitted = CGSize(width: max(host.width * scale, 1), height: max(host.height * scale, 1))
            let fittedRect = CGRect(
                x: (geo.size.width - fitted.width) / 2,
                y: (geo.size.height - fitted.height) / 2,
                width: fitted.width,
                height: fitted.height)
            let _ = cursorModel.setSurface(size: geo.size, contentRect: fittedRect)
            VideoFrameRendererView(
                pixelBuffer: rendererVM.latestPixelBuffer,
                displayMode: interactionVM.displayMode,
                renderer: rendererVM,
                pictureInPicture: pictureInPicture,
                letterbox: isPaper ? .clear : .black
            )
                .aspectRatio(host, contentMode: .fit)
                .frame(width: fitted.width, height: fitted.height)
                .scaleEffect(previewZoom, anchor: .center)
                .offset(previewOffset)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(isPaper ? ControlPaper.ink : ControlDesign.chrome.opacity(0.08), lineWidth: 1)
                )
                .contentShape(Rectangle())
                // View-only pinch-zoom + pan of the Pointer-mode preview so the user can read fine
                // detail. The trackpad still drives the cursor; this never touches `viewportZoom`
                // (Gestures-mode absolute mapping) or sends input. Clamp against the fitted picture.
                .gesture(
                    SimultaneousGesture(
                        MagnificationGesture()
                            .onChanged { value in
                                let delta = value / lastPreviewPinch
                                lastPreviewPinch = value
                                previewZoom = min(max(previewZoom * delta, 1.0), 4.0)
                                previewOffset = clampedPreviewOffset(previewOffset, zoom: previewZoom, in: fitted)
                            }
                            .onEnded { _ in lastPreviewPinch = 1.0 },
                        DragGesture()
                            .onChanged { g in
                                guard previewZoom > 1.0 else { return }
                                let dx = g.translation.width - lastPreviewDrag.width
                                let dy = g.translation.height - lastPreviewDrag.height
                                lastPreviewDrag = g.translation
                                previewOffset = clampedPreviewOffset(
                                    CGSize(width: previewOffset.width + dx, height: previewOffset.height + dy),
                                    zoom: previewZoom, in: fitted
                                )
                            }
                            .onEnded { _ in lastPreviewDrag = .zero }
                    )
                )
                .frame(width: geo.size.width, height: geo.size.height) // center the fitted picture
                .overlay {
                    if usesLocalCursor {
                        LocalCursorOverlay(cursor: cursorModel, contentZoom: previewZoom,
                                           pointsPerDesktopPoint: interactionVM.cursorViewPointsPerDesktopPoint)
                            .scaleEffect(previewZoom, anchor: .center)
                            .offset(previewOffset)
                    }
                }
        }
#else
        Color.black
#endif
    }

    /// Clamp the Pointer-preview pan so the magnified content can't be dragged off its own box.
    private func clampedPreviewOffset(_ proposed: CGSize, zoom: CGFloat, in size: CGSize) -> CGSize {
        guard zoom > 1.0 else { return .zero }
        let maxX = (size.width * (zoom - 1)) / 2
        let maxY = (size.height * (zoom - 1)) / 2
        return CGSize(width: min(max(proposed.width, -maxX), maxX),
                      height: min(max(proposed.height, -maxY), maxY))
    }

    /// Reset both zoom models (Gestures absolute-map zoom and Pointer-preview zoom) to identity.
    private func resetModernZoom() {
        viewportZoom = 1.0
        viewportOffset = .zero
        previewZoom = 1.0
        previewOffset = .zero
        lastPreviewPinch = 1.0
        lastPreviewDrag = .zero
    }

    private func modernTrackpadHeight(_ viewSize: CGSize) -> CGFloat {
        max(160, min(viewSize.height * 0.30, 290))
    }

    private func updateLocalCursorRelative(dx: Double, dy: Double) {
        guard let scale = interactionVM.cursorViewPointsPerDesktopPoint else { return }
        cursorModel.moveRelative(
            dx: dx,
            dy: dy,
            viewPointsPerDesktopPoint: scale)
    }

    @ViewBuilder
    private func modernTopPill() -> some View {
        HStack(spacing: 4) {
            modernModeButton(icon: "keyboard", label: "Keyboard",
                             active: isDeckOpen) {
                activeDeckMode = isDeckOpen ? nil : .preferredKeyboard
            }
            modernModeButton(icon: "cursorarrow", label: "Pointer",
                             active: modernInputMode == .pointer && !isDeckOpen) {
                activeDeckMode = nil
                // Don't carry a zoom from one mode into the other (different clamp models).
                resetModernZoom()
                modernInputMode = .pointer
            }
            modernModeButton(icon: "hand.draw", label: "Gestures",
                             active: modernInputMode == .gestures && !isDeckOpen) {
                activeDeckMode = nil
                resetModernZoom()
                modernInputMode = .gestures
            }
            modernMoreButton()
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Self.modernPanel.opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(ControlDesign.chrome.opacity(0.08), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.4), radius: 16, y: 8)
    }

    private func modernModeButton(icon: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 18, weight: .regular))
                Text(label).font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(active ? Self.modernAccent : ControlDesign.chrome.opacity(0.82))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(active ? Self.modernAccent.opacity(0.15) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func modernMoreButton() -> some View {
        ControlUIKitMenu(accessibilityLabel: String(localized: "More options")) {
            ControlMenuItem.action(String(localized: "Screenshot"), systemImage: "camera") { AppHaptics.selection(); captureScreenshot() }
            ControlMenuItem.action(String(localized: "Bluetooth"), systemImage: "magicmouse") { AppHaptics.selection(); isBluetoothStatusPresented = true }
            ControlMenuItem.action(
                annotationStore.isVisible ? String(localized: "Hide Markup") : String(localized: "Annotate"),
                systemImage: annotationStore.isVisible ? "pencil.slash" : "pencil.tip"
            ) { AppHaptics.selection(); annotationStore.isVisible.toggle() }
            ControlMenuItem.action(String(localized: "Terminal"), systemImage: "terminal.fill") { AppHaptics.selection(); isTerminalModePresented = true }
            ControlMenuItem.action(String(localized: "Screen AI"), systemImage: "sparkles") { AppHaptics.selection(); showScreenAITools = true }
            ControlMenuItem.action(String(localized: "Send Clipboard to Mac"), systemImage: "doc.on.clipboard") { AppHaptics.selection(); clipboardSync.pushToHost() }
            ControlMenuItem.action(
                clipboardSync.isSyncing ? String(localized: "Getting Clipboard…") : String(localized: "Get Clipboard from Mac"),
                systemImage: "arrow.down.doc"
            ) { AppHaptics.selection(); clipboardSync.requestFromHost() }
            ControlMenuItem.action(String(localized: "Switch Remote App (⌘Tab)"), systemImage: "command") { AppHaptics.selection(); sendCommandTab() }
            if RemotePictureInPictureController.isSupported {
                ControlMenuItem.action(
                    pictureInPicture.isActive ? String(localized: "Exit Picture in Picture") : String(localized: "Picture in Picture"),
                    systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter",
                    isDisabled: !pictureInPicture.isPossible && !pictureInPicture.isActive
                ) { AppHaptics.selection(); pictureInPicture.toggle() }
            }
            switchMacMenuItems
            ControlMenuItem.submenu(String(localized: "Display Size")) {
                displayModeMenuItem(.fitDisplay, title: String(localized: "Fit Display"), systemImage: "rectangle.arrowtriangle.2.inward")
                displayModeMenuItem(.fillScreen, title: String(localized: "Fill Screen"), systemImage: "rectangle.arrowtriangle.2.outward")
            }
            if displayLayoutViewModel.displays.count > 1 {
                ControlMenuItem.submenu(String(localized: "Switch Display")) {
                    for display in displayLayoutViewModel.displays {
                        ControlMenuItem.action(
                            display.name,
                            systemImage: displayLayoutViewModel.selectedDisplayID == display.id ? "checkmark" : "display"
                        ) { AppHaptics.selection(); requestDisplaySwitch(to: display.id) }
                    }
                }
            }
            ControlMenuItem.action(
                environment.showsStatsOverlay ? String(localized: "Hide Stats") : String(localized: "Stats"),
                systemImage: "chart.bar"
            ) { AppHaptics.selection(); environment.showsStatsOverlay.toggle() }
            ControlMenuItem.action(String(localized: "Controls & Help"), systemImage: "questionmark.circle") { AppHaptics.selection(); showsControlsHelp = true }
            ControlMenuItem.section {
                ControlMenuItem.action(String(localized: "Disconnect"), systemImage: "xmark.circle", isDestructive: true) { AppHaptics.selection(); onClose() }
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: "ellipsis").font(.system(size: 18, weight: .regular))
                Text("More").font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(ControlDesign.chrome.opacity(0.82))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private func modernBottomBar() -> some View {
        HStack(spacing: 6) {
            // Reset-zoom affordance — appears only when zoomed (either zoom model).
            if viewportZoom > 1.05 || previewZoom > 1.05 {
                modernBarButton(icon: "arrow.down.right.and.arrow.up.left") {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8)) { resetModernZoom() }
                }
                .accessibilityLabel("Reset zoom")
            }
            modernBarButton(icon: "camera") { captureScreenshot() }
                .accessibilityLabel("Take screenshot")
            if RemotePictureInPictureController.isSupported {
                modernBarButton(
                    icon: pictureInPicture.isActive ? "pip.exit" : "pip.enter",
                    active: pictureInPicture.isActive
                ) { pictureInPicture.toggle() }
                .disabled(!pictureInPicture.isPossible && !pictureInPicture.isActive)
                .opacity((!pictureInPicture.isPossible && !pictureInPicture.isActive) ? 0.35 : 1)
                .accessibilityLabel(pictureInPicture.isActive ? "Exit Picture in Picture" : "Picture in Picture")
            }
            modernBarButton(
                icon: bluetoothInput.isMouseConnected || bluetoothInput.isKeyboardConnected ? "magicmouse.fill" : "magicmouse",
                active: bluetoothInput.isMouseConnected || bluetoothInput.isKeyboardConnected
            ) { isBluetoothStatusPresented = true }
            .accessibilityLabel("Bluetooth mouse and keyboard")
            modernBarButton(
                icon: audioRenderer.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                active: audioRenderer.isActive && !audioRenderer.isMuted
            ) { audioRenderer.isMuted.toggle() }
            .accessibilityLabel(audioRenderer.isMuted ? "Unmute Mac audio" : "Mute Mac audio")
            modernBarButton(
                icon: "display",
                active: displayLayoutViewModel.isSwitchingDisplay
            ) {
                if displayLayoutViewModel.displays.count > 1 { cycleModernDisplay() }
            }
            // With one display there is nothing to switch to; don't offer a dead button.
            .disabled(displayLayoutViewModel.displays.count <= 1)
            .opacity(displayLayoutViewModel.displays.count <= 1 ? 0.35 : 1)
            .accessibilityLabel("Switch display")
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Self.modernPanel.opacity(0.94))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(ControlDesign.chrome.opacity(0.08), lineWidth: 1))
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }

    private func modernBarButton(icon: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(active ? Self.modernAccent : ControlDesign.chrome.opacity(0.82))
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func cycleModernDisplay() {
        let displays = displayLayoutViewModel.displays
        guard displays.count > 1 else { return }
        // Mirror the classic switcher's in-flight guard so a second tap can't race the switch,
        // and route through requestDisplaySwitch (which messages the host + drives the switching
        // banner) rather than selectDisplay alone, which only updates local mapping.
        guard !displayLayoutViewModel.isSwitchingDisplay else { return }
        if let currentID = displayLayoutViewModel.selectedDisplayID,
           let idx = displays.firstIndex(where: { $0.id == currentID }) {
            requestDisplaySwitch(to: displays[(idx + 1) % displays.count].id)
        } else if let first = displays.first {
            requestDisplaySwitch(to: first.id)
        }
    }

    private var effectiveSessionMode: SessionControlMode {
        environment.prefersViewOnly || sessionCoordinator.sessionMode == .viewOnly ? .viewOnly : .fullControl
    }

    private var unlockHostKey: String? {
        if let fp = sessionCoordinator.connectedHostFingerprint, !fp.isEmpty {
            return "sync:\(fp)"
        }
        if let id = sessionCoordinator.lastEndpoint?.id {
            return "sync:\(id.uuidString)"
        }
        if let name = sessionCoordinator.connectedHostName, !name.isEmpty {
            return "sync:\(name)"
        }
        return nil
    }

    private var hostLockedOverlay: some View {
        let canUnlock = sessionCoordinator.canOfferRemoteUnlock && effectiveSessionMode != .viewOnly
        let biometry = MacUnlockCredentialStore.currentBiometry
        let macName = sessionCoordinator.connectedHostName ?? "Your Mac"
        let showBiometricCard = canUnlock && hasSavedUnlockPassword && !showsManualUnlockField && MacUnlockCredentialStore.canAuthenticateDeviceOwner
        return ZStack {
            ControlDesign.chromeGround(0.84).ignoresSafeArea()
            RadialGradient(
                colors: [ControlDesign.primary.opacity(0.16), .clear],
                center: .top,
                startRadius: 20,
                endRadius: 340
            )
            .ignoresSafeArea()

            GeometryReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        Spacer(minLength: max(deviceSafeAreaInsets.top, proxy.safeAreaInsets.top, 20) + 16)

                        VStack(spacing: 18) {
                            ZStack {
                                Circle()
                                    .fill(ControlDesign.primary.opacity(0.18))
                                    .frame(width: 60, height: 60)
                                    .overlay {
                                        Circle()
                                            .strokeBorder(ControlDesign.primary.opacity(0.38), lineWidth: 1)
                                    }
                                Image(systemName: showBiometricCard ? biometry.symbolName : "lock.fill")
                                    .font(.system(size: 26, weight: .medium))
                                    .foregroundStyle(ControlDesign.primary)
                            }
                            .accessibilityHidden(true)

                            VStack(spacing: 8) {
                                Text("Unlock your Mac")
                                    .font(.title2.weight(.bold))
                                    .foregroundStyle(ControlDesign.chrome)

                                HStack(spacing: 6) {
                                    Image(systemName: "laptopcomputer")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(ControlDesign.primary)
                                    Text(macName)
                                        .font(.caption.weight(.semibold).monospaced())
                                        .foregroundStyle(ControlDesign.chrome.opacity(0.9))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(ControlDesign.chrome.opacity(0.08), in: Capsule())
                                .overlay {
                                    Capsule().strokeBorder(ControlDesign.chrome.opacity(0.12), lineWidth: 0.6)
                                }
                            }

                            if !canUnlock {
                                Text("Unlock your Mac directly to resume this session.")
                                    .font(.subheadline)
                                    .foregroundStyle(ControlDesign.chrome.opacity(0.75))
                                    .multilineTextAlignment(.center)
                            } else if showBiometricCard {
                                Text("Authenticate with \(biometry.displayName) to unlock \(macName).")
                                    .font(.subheadline)
                                    .foregroundStyle(ControlDesign.chrome.opacity(0.72))
                                    .multilineTextAlignment(.center)

                                ControlPrimaryButton(
                                    title: isUnlockSubmitting ? "Unlocking…" : "Unlock with \(biometry.displayName)",
                                    symbol: biometry.symbolName,
                                    isDisabled: isUnlockSubmitting,
                                    fillsWidth: true
                                ) {
                                    Task { await submitBiometricUnlock() }
                                }

                                if let unlockAuthError {
                                    Text(unlockAuthError)
                                        .font(.footnote)
                                        .foregroundStyle(ControlDesign.caution)
                                        .multilineTextAlignment(.center)
                                }
                                if unlockDidNotTake && !isUnlockSubmitting {
                                    Text("The Mac is still locked. Your saved password may have changed.")
                                        .font(.footnote)
                                        .foregroundStyle(ControlDesign.caution)
                                        .multilineTextAlignment(.center)
                                }

                                HStack(spacing: 20) {
                                    Button("Enter Password") {
                                        AppHaptics.selection()
                                        unlockAuthError = nil
                                        showsManualUnlockField = true
                                    }
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(ControlDesign.chrome.opacity(0.88))
                                    .frame(minHeight: ControlDesign.minTouchTarget)

                                    Button("Forget Saved") {
                                        AppHaptics.selection()
                                        confirmsForgetUnlockPassword = true
                                    }
                                    .confirmationDialog("Forget the saved password?", isPresented: $confirmsForgetUnlockPassword, titleVisibility: .visible) {
                                        Button("Forget Password", role: .destructive) {
                                            if let key = unlockHostKey {
                                                MacUnlockCredentialStore.deletePassword(for: key)
                                            }
                                            hasSavedUnlockPassword = false
                                            showsManualUnlockField = true
                                            unlockAuthError = nil
                                        }
                                    } message: {
                                        Text("You’ll type your Mac password to unlock \(macName) next time.")
                                    }
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(ControlDesign.chrome.opacity(0.55))
                                    .frame(minHeight: ControlDesign.minTouchTarget)
                                }
                            } else {
                                Text("Enter your Mac login password to unlock remotely.")
                                    .font(.subheadline)
                                    .foregroundStyle(ControlDesign.chrome.opacity(0.72))
                                    .multilineTextAlignment(.center)

                                HStack(spacing: 10) {
                                    Image(systemName: "key.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(ControlDesign.chrome.opacity(0.45))
                                    SecureField(
                                        "",
                                        text: $unlockPasswordText,
                                        prompt: Text("Mac login password").foregroundStyle(ControlDesign.chrome.opacity(0.42))
                                    )
                                    .font(.body)
                                    .textContentType(.password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .submitLabel(.go)
                                    .privacySensitive()
                                    .foregroundStyle(ControlDesign.chrome)
                                    .tint(ControlDesign.primary)
                                    .onSubmit { Task { await submitUnlock() } }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(ControlDesign.chrome.opacity(0.09), in: RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                                        .strokeBorder(ControlDesign.chrome.opacity(0.16), lineWidth: 0.75)
                                }

                                if MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                                    Toggle(isOn: $rememberUnlockPassword) {
                                        HStack(spacing: 8) {
                                            Image(systemName: biometry.symbolName)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(rememberUnlockPassword ? ControlDesign.primary : ControlDesign.chrome.opacity(0.55))
                                            Text("Save for \(biometry.displayName) Unlock")
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(ControlDesign.chrome.opacity(0.9))
                                        }
                                    }
                                    .toggleStyle(.switch)
                                    .tint(ControlDesign.primary)
                                }

                                if let unlockAuthError {
                                    Text(unlockAuthError)
                                        .font(.footnote)
                                        .foregroundStyle(ControlDesign.caution)
                                        .multilineTextAlignment(.center)
                                }
                                if unlockDidNotTake && !isUnlockSubmitting {
                                    Text("The Mac is still locked. Check the password and try again.")
                                        .font(.footnote)
                                        .foregroundStyle(ControlDesign.caution)
                                        .multilineTextAlignment(.center)
                                }

                                ControlPrimaryButton(
                                    title: isUnlockSubmitting
                                        ? "Unlocking…"
                                        : (rememberUnlockPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner
                                           ? "Unlock & Save \(biometry.displayName)"
                                           : "Unlock Mac"),
                                    symbol: rememberUnlockPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner
                                        ? biometry.symbolName
                                        : "lock.open.fill",
                                    isDisabled: unlockPasswordText.isEmpty || isUnlockSubmitting,
                                    fillsWidth: true
                                ) {
                                    Task { await submitUnlock() }
                                }

                                if hasSavedUnlockPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                                    Button {
                                        AppHaptics.selection()
                                        showsManualUnlockField = false
                                        Task { await submitBiometricUnlock() }
                                    } label: {
                                        Label("Use \(biometry.displayName) instead", systemImage: biometry.symbolName)
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(ControlDesign.chrome.opacity(0.88))
                                    }
                                    .frame(minHeight: ControlDesign.minTouchTarget)
                                }
                            }

                            Divider().overlay(ControlDesign.chrome.opacity(0.10))

                            HStack(spacing: 10) {
                                Button {
                                    AppHaptics.selection()
                                    sessionCoordinator.sendConnectionProbe()
                                } label: {
                                    Label("Refresh", systemImage: "arrow.clockwise")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(ControlDesign.chrome.opacity(0.9))
                                        .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget)
                                        .background(ControlDesign.chrome.opacity(0.08), in: Capsule())
                                        .overlay { Capsule().strokeBorder(ControlDesign.chrome.opacity(0.12), lineWidth: 0.6) }
                                }
                                .buttonStyle(ControlPressStyle())

                                Button {
                                    AppHaptics.selection()
                                    (onMinimize ?? onClose)()
                                } label: {
                                    Text(onMinimize != nil ? "Back to Macs" : "Disconnect")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(ControlDesign.chrome.opacity(0.75))
                                        .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget)
                                        .background(ControlDesign.chrome.opacity(0.05), in: Capsule())
                                        .overlay { Capsule().strokeBorder(ControlDesign.chrome.opacity(0.10), lineWidth: 0.6) }
                                }
                                .buttonStyle(ControlPressStyle())
                            }
                        }
                        .padding(24)
                        .frame(maxWidth: 344)
                        .background(Color(red: 0.11, green: 0.115, blue: 0.13).opacity(0.92), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 26, style: .continuous)
                                .strokeBorder(ControlDesign.chrome.opacity(0.12), lineWidth: 0.8)
                        }
                        .shadow(color: .black.opacity(0.5), radius: 32, y: 16)
                        .padding(.horizontal, 20)

                        Spacer(minLength: max(deviceSafeAreaInsets.bottom, proxy.safeAreaInsets.bottom, 24) + 16)
                    }
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .fontDesign(.default)
        .task(id: unlockHostKey) {
            refreshSavedUnlockState()
            if canUnlock,
               hasSavedUnlockPassword,
               !showsManualUnlockField,
               !didAutoPromptBiometricUnlock,
               MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                didAutoPromptBiometricUnlock = true
                await submitBiometricUnlock()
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
        guard sessionCoordinator.canOfferRemoteUnlock,
              effectiveSessionMode != .viewOnly,
              let key = unlockHostKey,
              !isUnlockSubmitting else { return }
        unlockAuthError = nil
        unlockDidNotTake = false
        do {
            let password = try await MacUnlockCredentialStore.authenticateAndLoadPassword(
                for: key,
                macName: sessionCoordinator.connectedHostName ?? "your Mac"
            )
            AppHaptics.selection()
            isUnlockSubmitting = true
            sessionCoordinator.sendUnlockPassword(password)
            unlockWatchdogTask?.cancel()
            unlockWatchdogTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                isUnlockSubmitting = false
                unlockDidNotTake = sessionCoordinator.hostLockState == .lockedOrLoginWindow
            }
        } catch MacUnlockCredentialStore.AuthError.cancelled {
            // User dismissed Face ID — leave button ready.
        } catch {
            unlockAuthError = error.localizedDescription
        }
    }

    @MainActor
    private func submitUnlock() async {
        guard sessionCoordinator.canOfferRemoteUnlock,
              effectiveSessionMode != .viewOnly,
              !unlockPasswordText.isEmpty,
              !isUnlockSubmitting else { return }
        unlockDidNotTake = false
        unlockAuthError = nil
        let password = unlockPasswordText
        let shouldSave = rememberUnlockPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner
        let hostKey = unlockHostKey
        let biometry = MacUnlockCredentialStore.currentBiometry
        let macName = sessionCoordinator.connectedHostName ?? "your Mac"

        var savedNow = false
        if shouldSave, let hostKey {
            do {
                try await MacUnlockCredentialStore.authenticateDeviceOwner(
                    reason: "Save password for \(biometry.displayName) Unlock on \(macName)"
                )
                savedNow = MacUnlockCredentialStore.savePassword(password, for: hostKey)
                hasSavedUnlockPassword = savedNow
            } catch MacUnlockCredentialStore.AuthError.cancelled {
                return
            } catch {
                unlockAuthError = error.localizedDescription
                return
            }
        }

        isUnlockSubmitting = true
        unlockPasswordText = ""
        sessionCoordinator.sendUnlockPassword(password)
        unlockWatchdogTask?.cancel()
        unlockWatchdogTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            isUnlockSubmitting = false
            let stillLocked = sessionCoordinator.hostLockState == .lockedOrLoginWindow
            unlockDidNotTake = stillLocked
            if stillLocked && savedNow, let hostKey {
                // Wrong password — don't retain it in Keychain.
                MacUnlockCredentialStore.deletePassword(for: hostKey)
                hasSavedUnlockPassword = false
            }
        }
    }

    private func captureScreenshot() {
        guard let pixelBuffer = activeVideoRenderer.latestPixelBuffer else {
            showTransientStatus(String(localized: "No picture to capture yet"))
            return
        }
        do {
            let url = try screenshotService.capture(pixelBuffer: pixelBuffer)
            showTransientStatus(String(localized: "Screenshot saved: \(url.lastPathComponent)"))
        } catch {
            showTransientStatus(String(localized: "Couldn’t save the screenshot"))
        }
    }

    @ViewBuilder
    private func videoLayer(viewSize: CGSize) -> some View {
#if canImport(UIKit) && !os(macOS)
        let rendered = activeVideoRenderer
        ZStack {
            VideoFrameRendererView(
                pixelBuffer: rendered.latestPixelBuffer,
                displayMode: interactionVM.displayMode,
                renderer: rendered,
                pictureInPicture: pictureInPicture,
                letterbox: isPaper ? .clear : .black
            )
                .overlay { if let rect = interactionVM.cursorContentRect { ControlPictureOutline(rect: rect) } }
                .scaleEffect(viewportZoom, anchor: .center)
                .offset(viewportOffset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            MirrorFullscreenGestureView(
                viewportZoom: viewportZoom,
                viewportOffset: viewportOffset,
                viewSize: viewSize,
                onTap: { pt in
                    cursorModel.place(at: pt)
                    interactionVM.handleTap(at: DesktopPoint(x: pt.x, y: pt.y))
                },
                onDoubleTap: { pt in
                    cursorModel.place(at: pt)
                    interactionVM.handleDoubleTap(at: DesktopPoint(x: pt.x, y: pt.y))
                },
                onRightClick: { pt in
                    cursorModel.place(at: pt)
                    interactionVM.handleTwoFingerTap(at: DesktopPoint(x: pt.x, y: pt.y))
                },
                onMiddleClick: { pt in
                    cursorModel.place(at: pt)
                    interactionVM.handleThreeFingerTap(at: DesktopPoint(x: pt.x, y: pt.y))
                },
                onDragChanged: { delta, loc in
                    cursorModel.place(at: loc)
                    if isSimulatorTouchMode {
                        lastSimulatorTouchPoint = loc
                        if !simulatorTouchDragActive {
                            simulatorTouchDragActive = true
                            interactionVM.beginDirectTouchDrag(at: DesktopPoint(x: loc.x, y: loc.y))
                        }
                    }
                    interactionVM.handleDragChanged(
                        translation: DesktopPoint(x: delta.width, y: delta.height),
                        currentViewPoint: DesktopPoint(x: loc.x, y: loc.y)
                    )
                },
                onDragEnded: {
                    if simulatorTouchDragActive {
                        simulatorTouchDragActive = false
                        interactionVM.endDirectTouchDrag(at: DesktopPoint(x: lastSimulatorTouchPoint.x, y: lastSimulatorTouchPoint.y))
                    } else {
                        interactionVM.handleDragEnded()
                    }
                },
                onScroll: { dx, dy in
                    interactionVM.handleScroll(deltaX: dx, deltaY: dy)
                },
                onViewportPan: { delta in
                    let newOffset = CGSize(
                        width: viewportOffset.width + delta.width,
                        height: viewportOffset.height + delta.height
                    )
                    viewportOffset = clampedViewportOffset(newOffset, zoom: viewportZoom, in: viewSize)
                },
                onPinchChanged: { scale, focalPoint in
                    applyPinch(scale: scale, focalPoint: focalPoint, viewSize: viewSize)
                },
                onPinchEnded: {
                    if viewportZoom < 1.15 {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.86)) {
                            viewportZoom = 1.0
                            viewportOffset = .zero
                        }
                    }
                },
                onLongPress: { pt in
                    cursorModel.place(at: pt)
                    interactionVM.toggleDragLock(at: DesktopPoint(x: pt.x, y: pt.y))
                },
                onPointerDelta: { delta in
                    let sensitivity = bluetoothInput.mouseSensitivity
                    let dx = Double(delta.width) * sensitivity
                    let dy = Double(delta.height) * sensitivity
                    interactionVM.sendRelativePointerMove(deltaX: dx, deltaY: dy)
                    if let scale = interactionVM.cursorViewPointsPerDesktopPoint {
                        cursorModel.moveRelative(dx: dx, dy: dy, viewPointsPerDesktopPoint: scale)
                    }
                }
            )
            .allowsHitTesting(!pictureInPicture.isActive)
            .overlay {
                // Cursorless capture: the host omits the macOS cursor from the video,
                // so the pointer is drawn locally for zero-latency hover feedback. The
                // overlay carries the viewport's zoom/pan to stay glued under magnify.
                if usesLocalCursor && !pictureInPicture.isActive {
                    LocalCursorOverlay(cursor: cursorModel, contentZoom: viewportZoom,
                                       pointsPerDesktopPoint: interactionVM.cursorViewPointsPerDesktopPoint)
                        .scaleEffect(viewportZoom, anchor: .center)
                        .offset(viewportOffset)
                }
            }

            if pictureInPicture.isActive {
                pictureInPicturePlaceholder
            }

            if annotationStore.isVisible && !pictureInPicture.isActive {
                AnnotationCanvasOverlay(store: annotationStore)
            }
        }
#else
        MirrorVideoPlaceholder(
            frameSize: nil,
            mapper: interactionVM.mapper
        )
#endif
    }

    private var pictureInPicturePlaceholder: some View {
        ZStack {
            ControlDesign.chromeGround(0.92).ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "pip.fill")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.75))
                Text("Streaming in Picture in Picture")
                    .font(.headline)
                    .foregroundStyle(ControlDesign.chrome)
                Text("Touch controls are paused while the floating window is active.")
                    .font(.footnote)
                    .foregroundStyle(ControlDesign.chrome.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                Button {
                    AppHaptics.selection()
                    pictureInPicture.stop()
                } label: {
                    Label("Return to full screen", systemImage: "pip.exit")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ControlDesign.chromeInverse)
                        .padding(.horizontal, 18)
                        .frame(minHeight: ControlDesign.minTouchTarget)
                        .background(ControlDesign.chrome, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(24)
        }
    }

    @ViewBuilder
    private func fullscreenBottomChrome(
        bottomInset: CGFloat,
        leadingInset: CGFloat = 0,
        trailingInset: CGFloat = 0
    ) -> some View {
        if isControlsHidden {
            // Minimal reveal hint: small eye pill anchored to bottom-trailing, always clear of notches & Duo vertical bars.
            HStack {
                Spacer()
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                        isControlsHidden = false
                    }
                } label: {
                    Image(systemName: "eye")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ControlDesign.chrome.opacity(0.55))
                        .frame(width: 44, height: 44)
                        .background(ControlDesign.chromeGround(0.22), in: Capsule())
                        .overlay(Capsule().strokeBorder(ControlDesign.chrome.opacity(0.14), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show controls")
            }
            .padding(.leading, max(leadingInset, 18))
            .padding(.trailing, max(trailingInset, 18))
            .padding(.bottom, max(bottomInset, 0) + 14)
        } else {
            VStack(spacing: 10) {
                if environment.showsStatsOverlay && isStatsVisible {
                    HStack {
                        Spacer()
                        MirrorHUD(
                            isDismissible: true,
                            fps: statsVM.fpsText,
                            latency: statsVM.latencyText,
                            bandwidth: statsVM.bitrateText,
                            onClose: {
                                isStatsVisible = false
                            }
                        )
                    }
                }

                #if !SCREENSHOTS
                if !sessionTipSeen {
                    ControlSessionQuickTipBanner(
                        isViewOnly: effectiveSessionMode == .viewOnly,
                        onOpenControls: {
                            withAnimation(reduceMotion ? nil : .snappy) { sessionTipSeen = true }
                            showsControlsHelp = true
                        },
                        onDismiss: {
                            withAnimation(reduceMotion ? nil : .snappy) { sessionTipSeen = true }
                        }
                    )
                }
                #endif

                chromePill
            }
            .padding(.leading, max(leadingInset, 14))
            .padding(.trailing, max(trailingInset, 14))
            .padding(.bottom, max(bottomInset, 0) + 12)
            .sheet(isPresented: $isBluetoothStatusPresented) {
                BluetoothInputStatusView(
                    controller: bluetoothInput,
                    onDismiss: { isBluetoothStatusPresented = false }
                )
            }
        }
    }

    @ViewBuilder
    private var chromePillMiddleControls: some View {
        if displayVMRequiresKeyboard && effectiveSessionMode != .viewOnly {
            ControlSessionButton(title: "Trackpad", symbol: "rectangle.and.hand.point.up.left",
                                 isActive: activeDeckMode == .trackpad) {
                AppHaptics.selection()
                deckDragOffset = 0
                withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.90)) {
                    activeDeckMode = (activeDeckMode == .trackpad) ? nil : .trackpad
                }
            }

            ControlSessionButton(title: "Keyboard", symbol: isDeckOpen ? "keyboard.chevron.compact.down" : "keyboard",
                                 isActive: activeDeckMode == .keyboard || activeDeckMode == .keyboardAndTrackpad || activeDeckMode == .systemKeyboard) {
                AppHaptics.selection()
                deckDragOffset = 0
                withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.90)) {
                    activeDeckMode = (activeDeckMode == .keyboard || activeDeckMode == .keyboardAndTrackpad || activeDeckMode == .systemKeyboard) ? nil : .preferredKeyboard
                }
            }
        }

        if displayLayoutViewModel.displays.count > 1 {
            ControlUIKitMenu(accessibilityLabel: String(localized: "Displays")) {
                displaysMenuItems
            } label: {
                ControlSessionLabel(title: "Displays", symbol: "display.2")
            }
            .disabled(displayLayoutViewModel.isSwitchingDisplay)
        }

        if let onOpenApps, sessionCoordinator.negotiatedCapabilities?.supportsAppStreaming == true {
            ControlSessionButton(title: "Apps", symbol: "macwindow") {
                AppHaptics.selection()
                exitMultiDisplay(notifyHost: true)
                onOpenApps()
            }
        }
    }

    /// Everyday controls stay visible; occasional actions use the native menu.
    /// On narrow windows (< ~370 pt), middle controls scroll horizontally while Macs & More stay pinned.
    private var chromePill: some View {
        let macsButton = ControlSessionButton(title: "Macs", symbol: "chevron.left", action: onMinimize ?? onClose)
        let moreButton = mirrorMoreMenu {
            ControlSessionLabel(title: "More", symbol: "ellipsis")
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                macsButton.frame(minWidth: 52)
                chromePillMiddleControls.frame(minWidth: 56)
                moreButton.frame(minWidth: 52)
            }

            HStack(spacing: 6) {
                macsButton.frame(width: 54)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        chromePillMiddleControls.frame(width: 60)
                    }
                }
                moreButton.frame(width: 54)
            }
        }
        .padding(8)
        .frame(maxWidth: 460)
        .background(ControlDesign.chromeGround(0.5), in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .controlGlass(radius: 30)
        .environment(\.colorScheme, isPaper ? .light : .dark)
        .tint(ControlDesign.chrome)
    }

    /// Mac switcher entries shared by the More menus.
    @ControlMenuBuilder
    private var switchMacMenuItems: [ControlMenuItem] {
        if let onSwitchMac, switchableMacs.count > 1 {
            ControlMenuItem.submenu(String(localized: "Switch Mac"), systemImage: "laptopcomputer.and.iphone") {
                for option in switchableMacs {
                    ControlMenuItem.action(
                        "\(option.name) · \(option.subtitle)",
                        systemImage: option.isCurrent ? "checkmark" : option.symbol,
                        isDisabled: option.isCurrent
                    ) {
                        guard !option.isCurrent else { return }
                        AppHaptics.selection()
                        onSwitchMac(option.id)
                    }
                }
            }
        }
    }

    private func displayModeMenuItem(
        _ mode: DisplayMappingEngine.DisplayMode,
        title: String,
        systemImage: String
    ) -> ControlMenuItem {
        let isCurrent = interactionVM.displayMode == mode
        return .action(title, systemImage: isCurrent ? "checkmark" : systemImage, isDisabled: isCurrent) {
            AppHaptics.selection()
            resetModernZoom()
            interactionVM.displayMode = mode
        }
    }

    @ControlMenuBuilder
    private var displaysMenuItems: [ControlMenuItem] {
        for display in displayLayoutViewModel.displays {
            let isSelected = displayLayoutViewModel.selectedDisplayID == display.id
            ControlMenuItem.action(display.name, systemImage: isSelected ? "checkmark" : nil, isDisabled: isSelected && !multiActive) {
                requestDisplaySwitch(to: display.id)
            }
        }
        if sessionCoordinator.negotiatedCapabilities?.supportsMultiDisplay == true {
            ControlMenuItem.action(
                multiActive ? String(localized: "Show one display") : String(localized: "Show all displays"),
                systemImage: "rectangle.on.rectangle"
            ) { toggleMultiDisplay() }
        }
    }

    /// Built by UIKit each time the menu opens and never rebuilt while open, so the
    /// constant session updates can no longer reset the menu or its Tools submenu.
    @ControlMenuBuilder
    private var mirrorMoreMenuItems: [ControlMenuItem] {
        switchMacMenuItems
        ControlMenuItem.submenu(String(localized: "Picture"), systemImage: "photo.on.rectangle") {
            displayModeMenuItem(.fitDisplay, title: String(localized: "Fit Display"), systemImage: "rectangle.arrowtriangle.2.inward")
            displayModeMenuItem(.fillScreen, title: String(localized: "Fill Screen"), systemImage: "rectangle.arrowtriangle.2.outward")
            ControlMenuItem.action(String(localized: "Reset zoom"), systemImage: "1.magnifyingglass") {
                viewportZoom = 1
                viewportOffset = .zero
            }
            ControlMenuItem.action(String(localized: "Take screenshot"), systemImage: "camera") { captureScreenshot() }
        }
        if RemotePictureInPictureController.isSupported {
            ControlMenuItem.action(
                pictureInPicture.isActive ? String(localized: "Exit Picture in Picture") : String(localized: "Picture in Picture"),
                systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter",
                isDisabled: !pictureInPicture.isPossible && !pictureInPicture.isActive
            ) {
                AppHaptics.selection()
                pictureInPicture.toggle()
            }
        }
        if effectiveSessionMode != .viewOnly {
            ControlMenuItem.submenu(String(localized: "Tools"), systemImage: "wrench.and.screwdriver") {
                ControlMenuItem.section {
                    ControlMenuItem.action(String(localized: "Terminal"), systemImage: "terminal") { isTerminalModePresented = true }
                    ControlMenuItem.action(
                        isFullScreenTrackpadOnly ? String(localized: "Exit Full-Screen Trackpad") : String(localized: "Full-Screen Trackpad"),
                        systemImage: "rectangle.and.hand.point.up.left"
                    ) {
                        AppHaptics.selection()
                        activeDeckMode = nil
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                            isFullScreenTrackpadOnly.toggle()
                        }
                    }
                    ControlMenuItem.action(
                        isSimulatorTouchMode ? String(localized: "Exit Simulator Touch Mode") : String(localized: "iOS Simulator Touch Mode"),
                        systemImage: "hand.draw"
                    ) {
                        AppHaptics.selection()
                        isSimulatorTouchMode.toggle()
                        showTransientStatus(isSimulatorTouchMode
                            ? String(localized: "Simulator Touch on · 1-finger drag swipes directly")
                            : String(localized: "Simulator Touch off"), duration: 2.5)
                    }
                    ControlMenuItem.action(String(localized: "Mission Control"), systemImage: "macwindow.on.rectangle") {
                        interactionVM.sendKey(keyCode: 126, action: .down, modifiers: [.control])
                        interactionVM.sendKey(keyCode: 126, action: .up, modifiers: [.control])
                    }
                    ControlMenuItem.action(String(localized: "Previous Desktop"), systemImage: "chevron.left.2") {
                        interactionVM.sendKey(keyCode: 123, action: .down, modifiers: [.control])
                        interactionVM.sendKey(keyCode: 123, action: .up, modifiers: [.control])
                    }
                    ControlMenuItem.action(String(localized: "Next Desktop"), systemImage: "chevron.right.2") {
                        interactionVM.sendKey(keyCode: 124, action: .down, modifiers: [.control])
                        interactionVM.sendKey(keyCode: 124, action: .up, modifiers: [.control])
                    }
                    ControlMenuItem.action(
                        annotationStore.isVisible ? String(localized: "Hide annotation") : String(localized: "Annotate"),
                        systemImage: "pencil.tip"
                    ) { annotationStore.isVisible.toggle() }
                    ControlMenuItem.action(String(localized: "Send File to Mac…"), systemImage: "arrow.up.doc") {
                        AppHaptics.selection()
                        fileTransfer.isImporterPresented = true
                    }
#if canImport(PhotosUI) && os(iOS)
                    ControlMenuItem.action(String(localized: "Send Photo or Video…"), systemImage: "photo.on.rectangle") {
                        AppHaptics.selection()
                        isPhotoPickerPresented = true
                    }
#endif
                    ControlMenuItem.action(String(localized: "Paste from iPhone (⌘V)"), systemImage: "doc.on.clipboard.fill") {
                        pastePhoneClipboardToMac()
                    }
#if !VAMP_APP_STORE || VAMP_CONTROL_APP
                    ControlMenuItem.action(String(localized: "Send clipboard to Mac"), systemImage: "doc.on.clipboard") { clipboardSync.pushToHost() }
                    ControlMenuItem.action(String(localized: "Get clipboard from Mac"), systemImage: "arrow.down.doc") { clipboardSync.requestFromHost() }
#endif
                }
                ControlMenuItem.section {
                    ControlMenuItem.action(String(localized: "Lock Mac"), systemImage: "lock") {
                        AppHaptics.selection()
                        _ = sessionCoordinator.sendShortcut(.lockScreen)
                    }
                    ControlMenuItem.action(String(localized: "Put Mac to Sleep"), systemImage: "moon.zzz") {
                        AppHaptics.selection()
                        if sessionCoordinator.sendShortcut(.sleepMac) {
                            showTransientStatus(String(localized: "Putting Mac to sleep…"))
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                onClose()
                            }
                        }
                    }
                }
            }
        }
        if displayLayoutViewModel.displays.count > 1 {
            ControlMenuItem.submenu(String(localized: "Displays"), systemImage: "display.2") {
                displaysMenuItems
            }
        }
        if let onOpenApps, sessionCoordinator.negotiatedCapabilities?.supportsAppStreaming == true {
            ControlMenuItem.action(String(localized: "Apps"), systemImage: "macwindow") {
                AppHaptics.selection()
                exitMultiDisplay(notifyHost: true)
                onOpenApps()
            }
        }
        ControlMenuItem.action(String(localized: "Mouse & keyboard"), systemImage: "magicmouse") { isBluetoothStatusPresented = true }
        ControlMenuItem.action(
            audioRenderer.isMuted ? String(localized: "Unmute audio") : String(localized: "Mute audio"),
            systemImage: "speaker.wave.2"
        ) { audioRenderer.isMuted.toggle() }
        if environment.showsStatsOverlay {
            ControlMenuItem.action(
                isStatsVisible ? String(localized: "Hide stats") : String(localized: "Show stats"),
                systemImage: "gauge.with.dots.needle.67percent"
            ) { isStatsVisible.toggle() }
        }
        ControlMenuItem.action(String(localized: "Hide controls"), systemImage: "eye.slash") {
            activeDeckMode = nil
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { isControlsHidden = true }
        }
        ControlMenuItem.action(String(localized: "Controls & help"), systemImage: "questionmark.circle") {
            AppHaptics.selection()
            sessionTipSeen = true
            showsControlsHelp = true
        }
        ControlMenuItem.section {
            ControlMenuItem.action(String(localized: "Disconnect"), systemImage: "xmark.circle", isDestructive: true) { onClose() }
        }
    }

    private func mirrorMoreMenu<LabelContent: View>(
        @ViewBuilder label: () -> LabelContent
    ) -> some View {
        ControlUIKitMenu(accessibilityLabel: String(localized: "More options")) {
            mirrorMoreMenuItems
        } label: {
            label()
        }
    }

    private static let mediaTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private func showTransientStatus(_ message: String, duration: TimeInterval = 3.0) {
        transientStatusTask?.cancel()
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { screenshotStatus = message }
        AccessibilityNotification.Announcement(message).post()
        transientStatusTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { screenshotStatus = "" }
        }
    }

    private func fileTransferPhaseLabel(_ transfer: ClientFileTransferManager.TransferState) -> String {
        let hostName = sessionCoordinator.connectedHostName ?? "Mac"
        switch transfer.status {
        case .preparing:
            return String(localized: "Preparing file…")
        case .waitingForMac:
            return String(localized: "Waiting for \(hostName) to accept…")
        case .sending:
            let sent = ByteCountFormatter.string(fromByteCount: transfer.transferredBytes, countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: transfer.totalBytes, countStyle: .file)
            return String(localized: "Sending · \(sent) / \(total)")
        case .receiving:
            let received = ByteCountFormatter.string(fromByteCount: transfer.transferredBytes, countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: transfer.totalBytes, countStyle: .file)
            return String(localized: "Receiving · \(received) / \(total)")
        case .completed(let detail):
            return detail.isEmpty ? String(localized: "Completed") : detail
        case .canceled:
            return String(localized: "Canceled")
        case .failed(let reason):
            return reason
        }
    }

    @ViewBuilder
    private var fileTransferBanner: some View {
        if let prompt = fileTransfer.incomingPrompt {
            let hostName = sessionCoordinator.connectedHostName ?? "Mac"
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(ControlDesign.primary.opacity(0.18))
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(ControlDesign.primary)
                    }
                    .frame(width: 34, height: 34)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(prompt.fileName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ControlDesign.chrome)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("From \(hostName) · \(ByteCountFormatter.string(fromByteCount: prompt.fileSize, countStyle: .file))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(ControlDesign.chrome.opacity(0.72))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 8) {
                    Button {
                        AppHaptics.selection()
                        fileTransfer.rejectIncomingTransfer()
                    } label: {
                        Text("Decline")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ControlDesign.chrome.opacity(0.88))
                            .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget)
                            .background(ControlDesign.chrome.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        AppHaptics.selection()
                        fileTransfer.acceptIncomingTransfer()
                    } label: {
                        Text("Accept")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget)
                            .background(ControlDesign.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
            .frame(maxWidth: 340)
            .background(
                RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous)
                    .fill(ControlDesign.chromeGround(0.84))
            )
            .overlay(
                RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous)
                    .strokeBorder(ControlDesign.chrome.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
            .fontDesign(.default)
            .padding(.horizontal, 16)
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if let transfer = fileTransfer.activeTransfer {
            let isProgressActive: Bool = {
                switch transfer.status {
                case .preparing, .waitingForMac, .sending, .receiving: return true
                case .completed, .canceled, .failed: return false
                }
            }()
            let isIndeterminate: Bool = {
                switch transfer.status {
                case .preparing, .waitingForMac: return true
                default: return false
                }
            }()
            let badgeIcon: String = {
                switch transfer.status {
                case .completed: return "checkmark.circle.fill"
                case .failed: return "exclamationmark.triangle.fill"
                default: return transfer.direction == .toMac ? "arrow.up.doc.fill" : "arrow.down.doc.fill"
                }
            }()
            let badgeTint: Color = {
                switch transfer.status {
                case .completed: return ControlDesign.available
                case .failed: return ControlDesign.caution
                case .canceled: return ControlDesign.chrome.opacity(0.65)
                default: return ControlDesign.primary
                }
            }()
            let subtitleTint: Color = {
                switch transfer.status {
                case .completed: return ControlDesign.available
                case .failed: return ControlDesign.caution
                default: return ControlDesign.chrome.opacity(0.72)
                }
            }()

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(badgeTint.opacity(0.18))
                        Image(systemName: badgeIcon)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(badgeTint)
                    }
                    .frame(width: 34, height: 34)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(transfer.fileName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ControlDesign.chrome)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(fileTransferPhaseLabel(transfer))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(subtitleTint)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)

                    if isProgressActive {
                        if isIndeterminate {
                            ProgressView()
                                .controlSize(.small)
                                .tint(ControlDesign.chrome.opacity(0.85))
                        } else {
                            Text("\(Int((transfer.progress * 100).rounded()))%")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(ControlDesign.chrome.opacity(0.88))
                        }
                        Button {
                            AppHaptics.selection()
                            fileTransfer.cancelActiveTransfer()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(ControlDesign.chrome.opacity(0.85))
                                .frame(width: 28, height: 28)
                                .background(ControlDesign.chrome.opacity(0.12), in: Circle())
                                .controlHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel transfer")
                    } else {
                        if fileTransfer.pendingReceivedFile != nil {
                            Button {
                                AppHaptics.selection()
                                fileTransfer.retrySavingReceivedFile()
                            } label: {
                                Text("Save")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 28)
                                    .background(ControlDesign.primary, in: Capsule())
                                    .controlHitTarget()
                            }
                            .buttonStyle(.plain)
                        }
                        Button {
                            AppHaptics.selection()
                            fileTransfer.dismissTransfer()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(ControlDesign.chrome.opacity(0.85))
                                .frame(width: 28, height: 28)
                                .background(ControlDesign.chrome.opacity(0.12), in: Circle())
                                .controlHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss")
                    }
                }

                if case .sending = transfer.status {
                    ProgressView(value: transfer.progress)
                        .tint(ControlDesign.primary)
                } else if case .receiving = transfer.status {
                    ProgressView(value: transfer.progress)
                        .tint(ControlDesign.primary)
                }
            }
            .padding(14)
            .frame(maxWidth: 340)
            .background(
                RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous)
                    .fill(ControlDesign.chromeGround(0.84))
            )
            .overlay(
                RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous)
                    .strokeBorder(ControlDesign.chrome.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
            .fontDesign(.default)
            .padding(.horizontal, 16)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

#if os(iOS)
    private var dictationBanner: some View {
        HStack(spacing: 8) {
            Circle().fill(ControlDesign.primary).frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(dictation.transcript.isEmpty ? "Listening…" : dictation.transcript)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ControlDesign.chrome)
                .lineLimit(2)
            Button {
                AppHaptics.selection()
                dictation.cancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.85))
                    .frame(width: 34, height: 34)
                    .background(ControlDesign.chrome.opacity(0.14), in: Circle())
                    .controlHitTarget()
            }
            .buttonStyle(ControlPressStyle())
            .accessibilityLabel("Cancel dictation")

            Button {
                AppHaptics.selection()
                dictation.stop()
            } label: {
                Text("Send")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .background(ControlDesign.primary, in: Capsule())
                    .controlHitTarget()
            }
            .buttonStyle(ControlPressStyle())
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .controlGlass(radius: 24, emphasis: .elevated)
    }
#endif

#if canImport(UIKit) && !os(macOS)
    private var activeDeckBinding: Binding<ControlDeckSurfaceMode>? {
        guard let current = activeDeckMode else { return nil }
        return Binding(
            get: { activeDeckMode ?? current },
            set: { activeDeckMode = $0 }
        )
    }

    private func pastePhoneClipboardToMac() {
        guard effectiveSessionMode != .viewOnly else { return }
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showTransientStatus(String(localized: "Clipboard is empty"), duration: 2)
            return
        }
        AppHaptics.selection()
        #if !VAMP_APP_STORE || VAMP_CONTROL_APP
        if clipboardSync.pushTextToHost(text) {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(70))
                interactionVM.sendKey(keyCode: 9, action: .down, modifiers: [.command])
                interactionVM.sendKey(keyCode: 9, action: .up, modifiers: [.command])
            }
        } else {
            interactionVM.sendText(text)
        }
        #else
        interactionVM.sendText(text)
        #endif
        showTransientStatus(String(localized: "Pasted from iPhone"), duration: 2)
    }

    private func mirrorInputDeck(
        style: ControlDeckLayoutStyle,
        mode: Binding<ControlDeckSurfaceMode>,
        isCompactHeight: Bool,
        composerBarInsets: EdgeInsets = EdgeInsets(),
        maxSheetHeight: CGFloat? = nil,
        preferredTrackpadHeight: CGFloat? = nil
    ) -> some View {
        ControlInputDeckView(
            mode: mode,
            draft: $composerDraft,
            macName: sessionCoordinator.connectedHostName ?? String(localized: "your Mac"),
            style: style,
            isInputEnabled: effectiveSessionMode != .viewOnly && displayVMRequiresKeyboard,
            isCompactHeight: isCompactHeight,
            composerBarInsets: composerBarInsets,
            maxSheetHeight: maxSheetHeight,
            isDictating: dictation.isRecording,
            trackpadSensitivity: bluetoothInput.mouseSensitivity,
            appliesFullTrackpadAcceleration: false,
            preferredTrackpadHeight: preferredTrackpadHeight,
            onSendKey: { keyCode, modifiers in
                interactionVM.sendKey(keyCode: keyCode, action: .down, modifiers: modifiers)
                interactionVM.sendKey(keyCode: keyCode, action: .up, modifiers: modifiers)
            },
            onSendText: { text in
                interactionVM.sendText(text)
            },
            onPasteClipboard: {
                pastePhoneClipboardToMac()
            },
            onToggleDictation: {
                guard effectiveSessionMode != .viewOnly else { return }
                dictation.toggle()
            },
            onTrackpadMove: { dx, dy in
                interactionVM.sendRelativePointerMove(deltaX: dx, deltaY: dy)
                updateLocalCursorRelative(dx: dx, dy: dy)
            },
            onTrackpadLeftClick: {
                interactionVM.sendPointerButton(.left, action: .click)
            },
            onTrackpadDoubleClick: {
                interactionVM.sendPointerButton(.left, action: .doubleClick)
            },
            onTrackpadRightClick: {
                interactionVM.sendPointerButton(.right, action: .click)
            },
            onTrackpadMiddleClick: {
                interactionVM.sendPointerButton(.middle, action: .click)
            },
            onTrackpadScroll: { dx, dy in
                interactionVM.sendScrollInput(deltaX: dx * 2.0, deltaY: dy * 2.0)
            },
            onTrackpadDragStart: {
                interactionVM.sendPointerButton(.left, action: .down)
            },
            onTrackpadDragEnd: {
                interactionVM.sendPointerButton(.left, action: .up)
            },
            onDragOffsetChanged: style == .sheet ? { offset in
                deckDragOffset = max(0, offset)
            } : nil,
            onDismiss: style == .sheet ? {
                withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.90)) {
                    activeDeckMode = nil
                    deckDragOffset = 0
                }
            } : nil
        ) {
            if style == .duoPane {
                HStack(spacing: 4) {
                    Button {
                        AppHaptics.selection()
                        (onMinimize ?? onClose)()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(ControlDesign.endInk)
                            .frame(width: 32, height: 34)
                            .background(ControlDesign.endFill, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(ControlPressStyle())
                    .accessibilityLabel(onMinimize != nil ? "Back to Macs" : "Disconnect")

                    mirrorMoreMenu {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(ControlDesign.chrome.opacity(0.86))
                            .frame(width: 32, height: 34)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("More options")
                }
            }
        }
    }
#endif

    private var chromeDivider: some View {
        Rectangle()
            .fill(ControlDesign.chrome.opacity(0.18))
            .frame(width: 1, height: 22)
            .padding(.horizontal, 6)
    }

    @ViewBuilder
    private func chromeIconButton(
        systemName: String,
        isActive: Bool = false,
        isDimmed: Bool = false,
        accent: Color = ControlDesign.chrome,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            chromeIconLabel(
                systemName: systemName,
                isActive: isActive,
                isDimmed: isDimmed,
                accent: accent,
                isDestructive: isDestructive
            )
        }
        .buttonStyle(.plain)
    }

    private func chromeIconLabel(
        systemName: String,
        isActive: Bool,
        isDimmed: Bool,
        accent: Color,
        isDestructive: Bool
    ) -> some View {
        ZStack {
            if isDestructive {
                Circle()
                    .fill(Color.red.opacity(0.95))
                    .frame(width: 30, height: 30)
            }
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(chromeIconForeground(
                    isActive: isActive,
                    isDimmed: isDimmed,
                    accent: accent,
                    isDestructive: isDestructive
                ))
        }
        .frame(width: 44, height: 44)
        .contentShape(Circle())
    }

    private func chromeIconForeground(
        isActive: Bool,
        isDimmed: Bool,
        accent: Color,
        isDestructive: Bool
    ) -> Color {
        if isDestructive { return .white }
        if isDimmed { return ControlDesign.chrome.opacity(0.38) }
        if isActive { return accent }
        return ControlDesign.chrome.opacity(0.82)
    }

    private var displayVMRequiresKeyboard: Bool {
        switch sessionCoordinator.phase {
        case .receiving, .waitingForMedia:
            return true
        default:
            return false
        }
    }

    private func requestDesktopReturn(to displayID: String) {
        guard sessionCoordinator.negotiatedCapabilities?.supportsAppStreaming == true,
              let sessionID = sessionCoordinator.activeSessionID,
              sessionCoordinator.phase == .receiving || sessionCoordinator.phase == .waitingForMedia else {
            requestDisplaySwitch(to: displayID)
            return
        }
        exitMultiDisplay(notifyHost: false)
        displayLayoutViewModel.beginDisplaySwitch(to: displayID)
        let request = StreamTargetSwitchRequestMessage(
            sessionID: sessionID,
            target: .display(displayID),
            launchIfNeeded: false,
            senderDeviceID: environment.clientIdentity.id
        )
        do {
            try environment.webRTCSessionManager.sendDataMessage(try DataChannelEnvelope.streamTargetSwitch(request))
        } catch {
            displayLayoutViewModel.failDisplaySwitch(
                reason: "Could not return to the desktop.",
                fallbackID: displayLayoutViewModel.hostSelectedDisplayID
            )
        }
    }

    private func requestDisplaySwitch(to displayID: String) {
        guard let sessionID = sessionCoordinator.activeSessionID else { return }
        guard sessionCoordinator.phase == .receiving || sessionCoordinator.phase == .waitingForMedia else { return }
        exitMultiDisplay(notifyHost: false)
        displayLayoutViewModel.beginDisplaySwitch(to: displayID)
        let message = DisplaySwitchRequestMessage(
            sessionID: sessionID,
            targetDisplayID: displayID,
            senderDeviceID: environment.clientIdentity.id
        )
        do {
            try environment.webRTCSessionManager.sendDataMessage(try DataChannelEnvelope.displaySwitch(message))
        } catch {
            displayLayoutViewModel.failDisplaySwitch(
                reason: "Could not request the display change.",
                fallbackID: displayLayoutViewModel.hostSelectedDisplayID
            )
        }
    }

    private func displayModeButton(
        _ mode: DisplayMappingEngine.DisplayMode,
        label: LocalizedStringKey,
        systemImage: String
    ) -> some View {
        Button {
            AppHaptics.selection()
            resetModernZoom()
            interactionVM.displayMode = mode
        } label: {
            Label(label, systemImage: interactionVM.displayMode == mode ? "checkmark" : systemImage)
        }
        .disabled(interactionVM.displayMode == mode)
    }

    /// Pinch-to-zoom on the video layer. Extracted so the gesture builder stays inside
    /// the type-checker's complexity budget.
    private func applyPinch(scale pinchScale: CGFloat, focalPoint: CGPoint, viewSize: CGSize) {
        let oldZoom = viewportZoom
        let newZoom = min(max(viewportZoom * pinchScale, 1.0), 5.0)
        viewportZoom = newZoom
        if newZoom <= 1.0 {
            viewportOffset = .zero
            return
        }
        // Preserve the remote pixel under the user's fingers instead of zooming around
        // the center of the phone.
        let ratio = newZoom / max(oldZoom, 0.001)
        let center = CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
        let anchoredWidth = viewportOffset.width
            + (1 - ratio) * (focalPoint.x - center.x - viewportOffset.width)
        let anchoredHeight = viewportOffset.height
            + (1 - ratio) * (focalPoint.y - center.y - viewportOffset.height)
        viewportOffset = clampedViewportOffset(
            CGSize(width: anchoredWidth, height: anchoredHeight), zoom: newZoom, in: viewSize)
    }

    private func clampedViewportOffset(_ proposed: CGSize, zoom: CGFloat, in viewSize: CGSize) -> CGSize {
        guard zoom > 1.0 else { return .zero }
        let fitted = interactionVM.mapper?.fittedContentRect
        let content = CGRect(
            x: CGFloat(fitted?.origin.x ?? 0),
            y: CGFloat(fitted?.origin.y ?? 0),
            width: fitted.map { CGFloat($0.size.width) } ?? viewSize.width,
            height: fitted.map { CGFloat($0.size.height) } ?? viewSize.height
        )
        let center = CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)

        func clampAxis(
            _ value: CGFloat,
            contentMin: CGFloat,
            contentMax: CGFloat,
            viewportLength: CGFloat,
            center: CGFloat
        ) -> CGFloat {
            let scaledMin = center + (contentMin - center) * zoom
            let scaledMax = center + (contentMax - center) * zoom
            if scaledMax - scaledMin <= viewportLength {
                return viewportLength / 2 - (scaledMin + scaledMax) / 2
            }
            return min(max(value, viewportLength - scaledMax), -scaledMin)
        }
        return CGSize(
            width: clampAxis(
                proposed.width,
                contentMin: content.minX,
                contentMax: content.maxX,
                viewportLength: viewSize.width,
                center: center.x
            ),
            height: clampAxis(
                proposed.height,
                contentMin: content.minY,
                contentMax: content.maxY,
                viewportLength: viewSize.height,
                center: center.y
            )
        )
    }

    private func sendCommandTab() {
        interactionVM.sendKey(keyCode: 48, action: .down, modifiers: [.command])
        interactionVM.sendKey(keyCode: 48, action: .up, modifiers: [.command])
    }
}

#if !canImport(UIKit) || os(macOS)
private struct MirrorVideoPlaceholder: View {
    let frameSize: DesktopSize?
    let mapper: ViewportCoordinateMapper?

    var body: some View {
        GeometryReader { _ in
            if let mapper {
                let fitted = mapper.fittedContentRect
                Rectangle()
                    .fill(Color(white: 0.08))
                    .frame(width: fitted.size.width, height: fitted.size.height)
                    .position(
                        x: fitted.origin.x + fitted.size.width / 2,
                        y: fitted.origin.y + fitted.size.height / 2
                    )
                    .overlay {
                        if let sz = frameSize {
                            Text("\(Int(sz.width))×\(Int(sz.height))")
                                .font(.caption2)
                                .foregroundStyle(ControlDesign.chrome.opacity(0.3))
                        }
                    }
            } else {
                Rectangle()
                    .fill(Color(white: 0.05))
            }
        }
    }
}
#endif

private struct MirrorHUD: View {
    let isDismissible: Bool
    let fps: String
    let latency: String
    let bandwidth: String
    let onClose: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text("stats")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(PR.dim)
                Spacer(minLength: 0)
                if isDismissible, let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(PR.dim)
                            .frame(width: 20, height: 20)
                            .background(ControlDesign.chrome.opacity(0.08), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(width: 20, height: 20)
                    .accessibilityLabel("Hide stats")
                }
            }
            hudLine("fps", fps)
            hudLine("latency", latency)
            hudLine("bw", bandwidth)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(ControlDesign.chromeGround(0.62))
        .clipShape(RoundedRectangle(cornerRadius: PR.r6))
    }

    private func hudLine(_ key: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(key)
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(PR.dim)
            Text(value)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundColor(PR.accent)
                .monospacedDigit()
        }
    }
}

#if canImport(UIKit) && !os(macOS)
private struct MirrorFullscreenGestureView: UIViewRepresentable {
    var viewportZoom: CGFloat
    var viewportOffset: CGSize
    var viewSize: CGSize

    var onTap: (CGPoint) -> Void
    var onDoubleTap: (CGPoint) -> Void
    var onRightClick: (CGPoint) -> Void
    var onMiddleClick: (CGPoint) -> Void = { _ in }
    var onDragChanged: (CGSize, CGPoint) -> Void
    var onDragEnded: () -> Void
    var onScroll: (Double, Double) -> Void
    var onViewportPan: (CGSize) -> Void
    var onPinchChanged: (CGFloat, CGPoint) -> Void
    var onPinchEnded: () -> Void
    var onLongPress: (CGPoint) -> Void
    var onPointerDelta: (CGSize) -> Void = { _ in }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        context.coordinator.setup(on: view)
        return view
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.teardown(from: uiView)
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let coordinator = context.coordinator
        coordinator.viewportZoom = viewportZoom
        coordinator.viewportOffset = viewportOffset
        coordinator.viewSize = viewSize
        coordinator.onTap = onTap
        coordinator.onDoubleTap = onDoubleTap
        coordinator.onRightClick = onRightClick
        coordinator.onMiddleClick = onMiddleClick
        coordinator.onDragChanged = onDragChanged
        coordinator.onDragEnded = onDragEnded
        coordinator.onScroll = onScroll
        coordinator.onViewportPan = onViewportPan
        coordinator.onPinchChanged = onPinchChanged
        coordinator.onPinchEnded = onPinchEnded
        coordinator.onLongPress = onLongPress
        coordinator.onPointerDelta = onPointerDelta
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var viewportZoom: CGFloat = 1
        var viewportOffset: CGSize = .zero
        var viewSize: CGSize = .zero

        var onTap: (CGPoint) -> Void = { _ in }
        var onDoubleTap: (CGPoint) -> Void = { _ in }
        var onRightClick: (CGPoint) -> Void = { _ in }
        var onMiddleClick: (CGPoint) -> Void = { _ in }
        var onDragChanged: (CGSize, CGPoint) -> Void = { _, _ in }
        var onDragEnded: () -> Void = {}
        var onScroll: (Double, Double) -> Void = { _, _ in }
        var onViewportPan: (CGSize) -> Void = { _ in }
        var onPinchChanged: (CGFloat, CGPoint) -> Void = { _, _ in }
        var onPinchEnded: () -> Void = {}
        var onLongPress: (CGPoint) -> Void = { _ in }
        var onPointerDelta: (CGSize) -> Void = { _ in }

        private var lastOneFingerTranslation: CGSize = .zero
        private var lastTwoFingerTranslation: CGSize = .zero
        private var twoFingerPansViewport: Bool = false
        private var scrollVelocity: CGSize = .zero
        private var momentumLink: CADisplayLink?
        private var lastHoverLocation: CGPoint?
        private weak var pinchRecognizer: UIPinchGestureRecognizer?

        func setup(on view: UIView) {
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTouchesRequired = 1
            doubleTap.numberOfTapsRequired = 2
            doubleTap.delegate = self

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
            singleTap.numberOfTouchesRequired = 1
            singleTap.numberOfTapsRequired = 1
            singleTap.require(toFail: doubleTap)
            singleTap.delegate = self

            let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
            twoFingerTap.numberOfTouchesRequired = 2
            twoFingerTap.numberOfTapsRequired = 1
            twoFingerTap.delegate = self

            let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap(_:)))
            threeFingerTap.numberOfTouchesRequired = 3
            threeFingerTap.numberOfTapsRequired = 1
            threeFingerTap.delegate = self

            let oneFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleOneFingerPan(_:)))
            oneFingerPan.minimumNumberOfTouches = 1
            oneFingerPan.maximumNumberOfTouches = 1
            oneFingerPan.delegate = self

            let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
            twoFingerPan.minimumNumberOfTouches = 2
            twoFingerPan.maximumNumberOfTouches = 2
            twoFingerPan.delegate = self

            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            pinch.delegate = self
            pinchRecognizer = pinch

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.5
            longPress.numberOfTouchesRequired = 1
            longPress.delegate = self

            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
            hover.delegate = self

            for recognizer in [singleTap, doubleTap, twoFingerTap, threeFingerTap, oneFingerPan, twoFingerPan, pinch, longPress, hover] {
                view.addGestureRecognizer(recognizer)
            }
        }

        func teardown(from view: UIView) {
            for recognizer in view.gestureRecognizers ?? [] {
                recognizer.delegate = nil
                view.removeGestureRecognizer(recognizer)
            }
            cancelMomentum()
        }

        private func adjustedPoint(_ point: CGPoint) -> CGPoint {
            guard viewportZoom != 1 || viewportOffset != .zero else {
                return point
            }

            let centerX = viewSize.width / 2
            let centerY = viewSize.height / 2

            return CGPoint(
                x: centerX + (point.x - centerX - viewportOffset.width) / viewportZoom,
                y: centerY + (point.y - centerY - viewportOffset.height) / viewportZoom
            )
        }

        @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            cancelMomentum()   // a tap stops an in-progress fling
            onTap(adjustedPoint(recognizer.location(in: view)))
        }

        @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            onDoubleTap(adjustedPoint(recognizer.location(in: view)))
        }

        @objc private func handleTwoFingerTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            onRightClick(adjustedPoint(recognizer.location(in: view)))
        }

        @objc private func handleThreeFingerTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            onMiddleClick(adjustedPoint(recognizer.location(in: view)))
        }

        @objc private func handleOneFingerPan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }

            switch recognizer.state {
            case .began:
                cancelMomentum()   // moving the cursor stops an in-progress fling
                lastOneFingerTranslation = .zero
            case .changed:
                let translation = recognizer.translation(in: view)
                let deltaX = translation.x - lastOneFingerTranslation.width
                let deltaY = translation.y - lastOneFingerTranslation.height
                lastOneFingerTranslation = CGSize(width: translation.x, height: translation.y)

                let scaledDelta = CGSize(width: deltaX / viewportZoom, height: deltaY / viewportZoom)
                onDragChanged(scaledDelta, adjustedPoint(recognizer.location(in: view)))
            case .ended, .cancelled, .failed:
                lastOneFingerTranslation = .zero
                onDragEnded()
            default:
                break
            }
        }

        @objc private func handleTwoFingerPan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }

            switch recognizer.state {
            case .began:
                cancelMomentum()
                lastTwoFingerTranslation = .zero
                scrollVelocity = .zero
                // Latch pan-vs-scroll at gesture start so a concurrent pinch
                // crossing the zoom threshold mid-gesture can't flip the mode.
                twoFingerPansViewport = viewportZoom > 1.05 || isPinching
            case .changed:
                let translation = recognizer.translation(in: view)
                let deltaX = translation.x - lastTwoFingerTranslation.width
                let deltaY = translation.y - lastTwoFingerTranslation.height
                lastTwoFingerTranslation = CGSize(width: translation.x, height: translation.y)

                if isPinching { twoFingerPansViewport = true }
                if twoFingerPansViewport {
                    onViewportPan(CGSize(width: deltaX, height: deltaY))
                } else {
                    // 1:1 finger-to-view-point gain; the coordinate mapper multiplies
                    // by the view→display ratio downstream. The old /3 divisor meant a
                    // full-screen swipe scrolled barely a third of a screen and the
                    // momentum fling threshold was almost never reached.
                    let sx = Double(-deltaX)
                    let sy = Double(deltaY)
                    onScroll(sx, sy)
                    // Track the most recent scroll velocity for inertial fling.
                    scrollVelocity = CGSize(width: sx, height: sy)
                }
            case .ended:
                lastTwoFingerTranslation = .zero
                if !twoFingerPansViewport { startMomentum() }
            case .cancelled, .failed:
                lastTwoFingerTranslation = .zero
            default:
                break
            }
        }

        // MARK: Inertial (momentum) scroll

        private var lastMomentumTimestamp: CFTimeInterval = 0

        private final class WeakDisplayLinkTarget: NSObject {
            weak var owner: Coordinator?
            init(_ owner: Coordinator) { self.owner = owner }
            @objc func step(_ link: CADisplayLink) {
                owner?.momentumTick(link)
            }
        }

        private func startMomentum() {
            let speed = (scrollVelocity.width * scrollVelocity.width
                         + scrollVelocity.height * scrollVelocity.height).squareRoot()
            guard speed > 1.5 else { return }
            momentumLink?.invalidate()
            lastMomentumTimestamp = 0
            let link = CADisplayLink(target: WeakDisplayLinkTarget(self), selector: #selector(WeakDisplayLinkTarget.step(_:)))
            link.add(to: .main, forMode: .common)
            momentumLink = link
        }

        private func cancelMomentum() {
            momentumLink?.invalidate()
            momentumLink = nil
            lastMomentumTimestamp = 0
            scrollVelocity = .zero
        }

        private func momentumTick(_ link: CADisplayLink) {
            let dt: Double
            if lastMomentumTimestamp > 0 {
                dt = min(max(link.timestamp - lastMomentumTimestamp, 1.0 / 240.0), 1.0 / 20.0)
            } else {
                dt = 1.0 / 60.0
            }
            lastMomentumTimestamp = link.timestamp
            let frameScale = dt * 60.0
            onScroll(Double(scrollVelocity.width) * frameScale, Double(scrollVelocity.height) * frameScale)
            let decay = CGFloat(pow(0.92, frameScale))
            scrollVelocity = CGSize(width: scrollVelocity.width * decay,
                                    height: scrollVelocity.height * decay)
            let speed = (scrollVelocity.width * scrollVelocity.width
                         + scrollVelocity.height * scrollVelocity.height).squareRoot()
            if speed < 0.4 { cancelMomentum() }
        }

        @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began:
                cancelMomentum()
                twoFingerPansViewport = true
            case .changed:
                guard let view = recognizer.view else { return }
                onPinchChanged(recognizer.scale, recognizer.location(in: view))
                recognizer.scale = 1
            case .ended, .cancelled:
                onPinchEnded()
            default:
                break
            }
        }

        private var isPinching: Bool {
            guard let pinchRecognizer else { return false }
            return pinchRecognizer.state == .began || pinchRecognizer.state == .changed
        }

        @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began, let view = recognizer.view else { return }
            onLongPress(adjustedPoint(recognizer.location(in: view)))
        }

        @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let location = recognizer.location(in: view)
            switch recognizer.state {
            case .began:
                lastHoverLocation = location
            case .changed:
                guard let last = lastHoverLocation else {
                    lastHoverLocation = location
                    return
                }
                let dx = location.x - last.x
                let dy = location.y - last.y
                lastHoverLocation = location
                if dx != 0 || dy != 0 {
                    onPointerDelta(CGSize(width: dx, height: dy))
                }
            case .ended, .cancelled, .failed:
                lastHoverLocation = nil
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer is UIHoverGestureRecognizer || other is UIHoverGestureRecognizer {
                return true
            }
            let isPinch = gestureRecognizer is UIPinchGestureRecognizer
            let otherIsPinch = other is UIPinchGestureRecognizer
            let isTwoFingerPan = (gestureRecognizer as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2
            let otherIsTwoFingerPan = (other as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2

            return (isPinch && otherIsTwoFingerPan) || (otherIsPinch && isTwoFingerPan)
        }
    }
}
#endif

