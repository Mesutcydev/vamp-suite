import SwiftUI
import SharedModels
import SharedProtocol
import SharedUtilities
import TransportWebRTC
#if canImport(UIKit)
import UIKit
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
    let environment: ClientAppEnvironment
    @ObservedObject var rendererVM: VideoRendererViewModel
    @ObservedObject var statsVM: SessionStatsViewModel
    @ObservedObject var pictureInPicture: RemotePictureInPictureController
    let onClose: () -> Void
    /// Opens the app-window browser on the same session. Nil hides the Apps control.
    let onOpenApps: (() -> Void)?
    /// True when returning from app windows: ask the host to switch its display back on appear.
    let restoresDesktop: Bool
    /// Back to the caller's home with the session still running. Nil makes "Macs" end the session.
    let onMinimize: (() -> Void)?

    @StateObject private var interactionVM: RemoteInteractionViewModel
    @StateObject private var multiDisplay: MultiDisplayRenderer
    @StateObject private var cursorModel = LocalCursorModel()
    @State private var multiActive = false
    @ObservedObject private var sessionCoordinator: ClientSessionCoordinator
    @ObservedObject private var displayLayoutViewModel: DisplayLayoutViewModel
    @State private var isKeyboardOverlayPresented = false
    @State private var isSystemKeyboardVisible = false
    private var keyboardOverlayBottomPad: CGFloat {
        isSystemKeyboardVisible ? 0 : deviceSafeAreaInsets.bottom
    }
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
    @State private var multiDisplaysCountBeforePiP: Int?
    @State private var isControlsHidden = false
    @State private var isBluetoothStatusPresented = false
    @State private var isTerminalModePresented = false
    @State private var showsControlsHelp = false
    @State private var showsFullGuide = false
    @AppStorage(ControlGuidanceKeys.sessionTipSeen) private var sessionTipSeen = false
    @State private var unlockPasswordText = ""
    @State private var isUnlockSubmitting = false
    /// The host never reports an unlock result; set when the Mac is still locked afterwards.
    @State private var unlockDidNotTake = false
    @State private var screenshotStatus = ""
    @State private var showScreenAITools = false
    @StateObject private var terminalSession = ClientTerminalSessionManager()
    @StateObject private var clipboardSync = ClientClipboardSyncManager()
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
        onMinimize: (() -> Void)? = nil
    ) {
        self.environment = environment
        self.rendererVM = rendererVM
        self.statsVM = statsVM
        self.pictureInPicture = pictureInPicture
        self.onClose = onClose
        self.onOpenApps = onOpenApps
        self.restoresDesktop = restoresDesktop
        self.onMinimize = onMinimize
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
    }

    // MARK: - Multi-display (Tier 4a)

    // Anchored at the TOP, clear of the bottom session control bar (which is its own
    // `.overlay(alignment: .bottom)`). Two bottom overlays previously stacked, so this one
    // sat on top of the controls and ate their taps.
    @ViewBuilder private var multiDisplayBar: some View {
        if displayLayoutViewModel.displays.count > 1 && !isKeyboardOverlayPresented {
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

    private var currentPrimaryDisplayID: String? {
        displayLayoutViewModel.hostSelectedDisplayID
            ?? displayLayoutViewModel.primaryDisplay?.id
            ?? displayLayoutViewModel.displays.first?.id
    }

    private func toggleMultiDisplay() {
        let displays = displayLayoutViewModel.displays
        guard displays.count > 1, let primary = currentPrimaryDisplayID else { return }
        if multiActive {
            multiActive = false
            multiDisplay.setActive(count: 1)
            sessionCoordinator.setStreamedDisplays([primary])
            interactionVM.focusedDisplayOverride = nil
        } else {
            let ordered = [primary] + displays.map(\.id).filter { $0 != primary }
            sessionCoordinator.setStreamedDisplays(ordered)
            multiDisplay.setActive(count: ordered.count)
            multiActive = true
        }
    }

    private func focusDisplay(_ wireID: UInt8) {
        multiDisplay.focus(wireID)
        // The main surface now shows that display; point input at it too. Wire 0 is the
        // primary, then the rest in the order `toggleMultiDisplay` handed the host.
        let displays = displayLayoutViewModel.displays
        let primary = currentPrimaryDisplayID
        let ordered = displays.filter { $0.id == primary } + displays.filter { $0.id != primary }
        interactionVM.focusedDisplayOverride = wireID == 0 || Int(wireID) >= ordered.count
            ? nil : ordered[Int(wireID)]
        sessionCoordinator.requestKeyframeRefresh(reason: "multi-display focus")
    }

    var body: some View {
        GeometryReader { proxy in
            Group {
                if let fold, fold.isHalfOpen {
                    deckStreamContent(viewSize: proxy.size, fold: fold)
                } else {
                    classicStreamContent(viewSize: proxy.size, safeAreaInsets: proxy.safeAreaInsets)
                }
            }
#if canImport(UIKit) && !os(macOS)
            .background {
                ControlHingeReader(fold: $fold)
                MirrorSafeAreaInsetsReader(insets: $deviceSafeAreaInsets)
            }
#endif
            .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: fold?.isHalfOpen)
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    multiDisplayBar
                    if !screenshotStatus.isEmpty {
                        Text(screenshotStatus)
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Capsule().fill(Color.black.opacity(0.72)))
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.top, max(deviceSafeAreaInsets.top, proxy.safeAreaInsets.top, 12) + 8)
            }
            .onDisappear { multiDisplay.stopAll() }
            .onAppear {
                if restoresDesktop, let displayID = currentPrimaryDisplayID {
                    requestDisplaySwitch(to: displayID)
                }
                interactionVM.updateViewSize(DesktopSize(width: proxy.size.width, height: proxy.size.height))
                if let rect = interactionVM.cursorContentRect {
                    cursorModel.setSurface(size: proxy.size, contentRect: rect)
                }
            }
            .onChangeCompat(of: proxy.size) { newSize in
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
                interactionVM.refreshMapping()
                if let rect = interactionVM.cursorContentRect {
                    cursorModel.setSurface(size: proxy.size, contentRect: rect)
                }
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
            interactionVM.pointerSensitivity = bluetoothInput.mouseSensitivity
            interactionVM.updateForConnectionState(sessionCoordinator.phase == .receiving ? .connected : .disconnected)
            bluetoothInput.sink = interactionVM
            bluetoothInput.startObserving()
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
            sessionCoordinator.onTerminalReady = { [weak terminalSession = terminalSession] msg in terminalSession?.receiveReady(msg) }
            sessionCoordinator.onTerminalOutput = { [weak terminalSession = terminalSession] msg in terminalSession?.receiveOutput(msg) }
            sessionCoordinator.onTerminalClose = { [weak terminalSession = terminalSession] msg in terminalSession?.receiveClose(msg) }
            sessionCoordinator.onClipboardSync = { [weak clipboardSync = clipboardSync] msg in clipboardSync?.receive(msg) }
            for await state in environment.webRTCSessionManager.connectionStateUpdates() {
                interactionVM.updateForConnectionState(state)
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
        }
        .onChangeCompat(of: environment.prefersViewOnly) { _ in
            interactionVM.sessionMode = effectiveSessionMode
        }
        .onChangeCompat(of: bluetoothInput.mouseSensitivity) { newValue in
            interactionVM.pointerSensitivity = newValue
        }
        .onChangeCompat(of: rendererVM.frameSize) { frameSize in
            // New frame arriving after a display switch — clear the
            // `isSwitchingDisplay` flag so the switcher button re-enables.
            // Without this, the button greys out after the first switch and
            // can never return to the original display.
            guard frameSize != nil else { return }
            displayLayoutViewModel.noteFirstFrameAfterSwitch()
            pictureInPicture.notifyPlaybackStateChanged()
        }
        .onChangeCompat(of: rendererVM.hasDecodedFrame) { _ in
            pictureInPicture.notifyPlaybackStateChanged()
        }
        .onChange(of: pictureInPicture.isActive) { _, active in
            if active {
                if viewportZoom > 1.01 || viewportOffset != .zero {
                    viewportZoom = 1.0
                    viewportOffset = .zero
                }
                if multiActive {
                    multiDisplaysCountBeforePiP = displayLayoutViewModel.displays.count
                    multiDisplay.setActive(count: 1)
                }
            } else if let priorCount = multiDisplaysCountBeforePiP {
                multiDisplaysCountBeforePiP = nil
                if multiActive {
                    multiDisplay.setActive(count: priorCount)
                }
            }
        }
        .onChange(of: pictureInPicture.lastErrorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            screenshotStatus = message
            pictureInPicture.lastErrorMessage = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if screenshotStatus == message { screenshotStatus = "" }
            }
        }
        .onDisappear {
            isKeyboardOverlayPresented = false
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
                frameProvider: { rendererVM.latestPixelBuffer },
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
                .preferredColorScheme(.dark)
                .presentationSizing(.page)
        }
#if canImport(UIKit) && !os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            withAnimation(.easeOut(duration: 0.22)) {
                isSystemKeyboardVisible = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.22)) {
                isSystemKeyboardVisible = false
            }
        }
#endif
    }

    private var shouldPauseBluetoothKeyboard: Bool {
        isKeyboardOverlayPresented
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

    // MARK: - Classic content (verbatim — unchanged behavior)

    @ViewBuilder
    private func classicStreamContent(viewSize: CGSize, safeAreaInsets: EdgeInsets) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()

            videoLayer(viewSize: viewSize)

            if sessionCoordinator.hostLockState == .lockedOrLoginWindow {
                hostLockedOverlay
            }
        }
        .overlay(alignment: fold?.isVertical == true ? .bottomTrailing : .bottom) {
            if !isKeyboardOverlayPresented
                && !annotationStore.isVisible
                && sessionCoordinator.hostLockState != .lockedOrLoginWindow {
                let effectiveBottom = max(safeAreaInsets.bottom, deviceSafeAreaInsets.bottom)
                if let fold, fold.isVertical {
                    // Open flat like a book: the controls stay on the right page, off the crease.
                    fullscreenBottomChrome(bottomInset: effectiveBottom)
                        .frame(width: max(viewSize.width - fold.crease - ControlFold.gutter - deviceSafeAreaInsets.trailing, 0))
                        .padding(.trailing, deviceSafeAreaInsets.trailing)
                } else {
                    fullscreenBottomChrome(bottomInset: effectiveBottom)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if isKeyboardOverlayPresented && sessionCoordinator.hostLockState != .lockedOrLoginWindow {
                KeyboardOverlayView(
                    interactionVM: interactionVM,
                    onDismiss: { isKeyboardOverlayPresented = false }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, keyboardOverlayBottomPad)
            }
        }
    }

    // MARK: - Half-folded Duo deck

    /// A half-folded Duo is a small laptop. The Mac's screen takes the far side of the crease
    /// (above it when held like a laptop, the left page when held like a book) and the near side,
    /// under the thumbs, is a trackpad with the session controls. View Only sessions take no
    /// input, so their near side says so instead of offering a trackpad that would do nothing.
    @ViewBuilder
    private func deckStreamContent(viewSize: CGSize, fold: ControlFold) -> some View {
        let gutter = ControlFold.gutter
        let insets = EdgeInsets(top: max(deviceSafeAreaInsets.top, 12), leading: max(deviceSafeAreaInsets.leading, 12),
                                bottom: max(deviceSafeAreaInsets.bottom, 10), trailing: max(deviceSafeAreaInsets.trailing, 12))
        let layout = fold.isVertical ? AnyLayout(HStackLayout(spacing: gutter * 2))
                                     : AnyLayout(VStackLayout(spacing: gutter * 2))
        ZStack {
            Color.black.ignoresSafeArea()
            layout {
                deckVideo
                    .frame(width: fold.isVertical ? max(fold.crease - gutter - insets.leading, 0) : nil,
                           height: fold.isVertical ? nil : max(fold.crease - gutter - insets.top, 0))
                deck
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(insets)

            if sessionCoordinator.hostLockState == .lockedOrLoginWindow {
                hostLockedOverlay
            }
        }
        .environment(\.colorScheme, .dark)
        .overlay(alignment: .bottom) {
            if isKeyboardOverlayPresented {
                KeyboardOverlayView(
                    interactionVM: interactionVM,
                    onDismiss: { isKeyboardOverlayPresented = false }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, keyboardOverlayBottomPad)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isKeyboardOverlayPresented)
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
                                   renderer: rendererVM, pictureInPicture: pictureInPicture)
                .frame(width: geo.size.width, height: geo.size.height)
                .onAppear { cursorModel.setSurface(size: geo.size, contentRect: rect) }
                .onChange(of: rect) { _, newRect in
                    cursorModel.setSurface(size: geo.size, contentRect: newRect)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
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

    /// The near side of the deck: stats when asked for, the trackpad, then the usual controls.
    private var deck: some View {
        VStack(spacing: 12) {
            if environment.showsStatsOverlay {
                HStack {
                    Spacer()
                    MirrorHUD(isDismissible: true, fps: statsVM.fpsText, latency: statsVM.latencyText,
                              bandwidth: statsVM.bitrateText, onClose: { environment.showsStatsOverlay = false })
                }
            }
            if effectiveSessionMode == .viewOnly {
                deckViewOnlyNote
            } else if !isKeyboardOverlayPresented {
                TrackpadSurfaceView(interactionVM: interactionVM, onRelativeMove: { dx, dy in
                    updateLocalCursorRelative(dx: dx, dy: dy)
                })
                .allowsHitTesting(!pictureInPicture.isActive)
                .opacity(pictureInPicture.isActive ? 0.35 : 1)
                .transition(.opacity)
            } else {
                Spacer(minLength: 0)
            }
            if !isKeyboardOverlayPresented && !annotationStore.isVisible {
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
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Modern theme (portrait trackpad layout)

    private static let modernAccent = Color.white
    private static let modernPanel = Color(white: 0.10)

    @ViewBuilder
    private func modernStreamContent(viewSize: CGSize, safeAreaInsets: EdgeInsets) -> some View {
        let isLandscape = viewSize.width > viewSize.height
        ZStack {
            Color.black.ignoresSafeArea()

            // Gestures mode: the video is the full-bleed, interactive layer (correct absolute
            // mapping) in BOTH orientations. Keep its taps from leaking through while the keyboard
            // overlay is up, and give the pinch-zoom the same interactive spring the classic dev
            // view uses — applied at this modern call site only, so the shared `videoLayer` stays
            // verbatim for the classic path.
            if modernInputMode == .gestures {
                videoLayer(viewSize: viewSize)
                    .allowsHitTesting(!isKeyboardOverlayPresented)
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
        .environment(\.colorScheme, .dark)
        .overlay(alignment: .bottom) {
            if isKeyboardOverlayPresented {
                KeyboardOverlayView(
                    interactionVM: interactionVM,
                    onDismiss: { isKeyboardOverlayPresented = false }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, keyboardOverlayBottomPad)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isKeyboardOverlayPresented)
        .animation(.easeInOut(duration: 0.2), value: modernInputMode)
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

                if !isKeyboardOverlayPresented {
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

            if !isKeyboardOverlayPresented {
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
        let leadingPad = max(safeAreaInsets.leading, 16)
        let trailingPad = max(safeAreaInsets.trailing, 16)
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
            if modernInputMode == .pointer, !isKeyboardOverlayPresented {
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
            if !isKeyboardOverlayPresented {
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
                pictureInPicture: pictureInPicture
            )
                .aspectRatio(host, contentMode: .fit)
                .frame(width: fitted.width, height: fitted.height)
                .scaleEffect(previewZoom, anchor: .center)
                .offset(previewOffset)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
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
                             active: isKeyboardOverlayPresented) {
                isKeyboardOverlayPresented.toggle()
            }
            modernModeButton(icon: "cursorarrow", label: "Pointer",
                             active: modernInputMode == .pointer && !isKeyboardOverlayPresented) {
                isKeyboardOverlayPresented = false
                // Don't carry a zoom from one mode into the other (different clamp models).
                resetModernZoom()
                modernInputMode = .pointer
            }
            modernModeButton(icon: "hand.draw", label: "Gestures",
                             active: modernInputMode == .gestures && !isKeyboardOverlayPresented) {
                isKeyboardOverlayPresented = false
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
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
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
            .foregroundColor(active ? Self.modernAccent : Color.white.opacity(0.82))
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
        Menu {
            Button { AppHaptics.selection(); captureScreenshot() } label: { Label("Screenshot", systemImage: "camera") }
            Button { AppHaptics.selection(); isBluetoothStatusPresented = true } label: { Label("Bluetooth", systemImage: "magicmouse") }
            Button { AppHaptics.selection(); annotationStore.isVisible.toggle() } label: {
                Label(annotationStore.isVisible ? "Hide Markup" : "Annotate", systemImage: annotationStore.isVisible ? "pencil.slash" : "pencil.tip")
            }
            Button { AppHaptics.selection(); isTerminalModePresented = true } label: { Label("Terminal", systemImage: "terminal.fill") }
            Button { AppHaptics.selection(); showScreenAITools = true } label: { Label("Screen AI", systemImage: "sparkles") }
            Button { AppHaptics.selection(); clipboardSync.pushToHost() } label: { Label("Send Clipboard to Mac", systemImage: "doc.on.clipboard") }
            Button { AppHaptics.selection(); clipboardSync.requestFromHost() } label: {
                Label(clipboardSync.isSyncing ? "Getting Clipboard…" : "Get Clipboard from Mac", systemImage: "arrow.down.doc")
            }
            Button { AppHaptics.selection(); sendCommandTab() } label: {
                Label("Switch Remote App (⌘Tab)", systemImage: "command")
            }
            if RemotePictureInPictureController.isSupported {
                Button { AppHaptics.selection(); pictureInPicture.toggle() } label: {
                    Label(
                        pictureInPicture.isActive ? "Exit Picture in Picture" : "Picture in Picture",
                        systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter"
                    )
                }
                .disabled(!pictureInPicture.isPossible && !pictureInPicture.isActive)
            }
            Menu("Display Size") {
                displayModeButton(.fitDisplay, label: "Fit Display", systemImage: "rectangle.arrowtriangle.2.inward")
                displayModeButton(.fillScreen, label: "Fill Screen", systemImage: "rectangle.arrowtriangle.2.outward")
            }
            if displayLayoutViewModel.displays.count > 1 {
                Menu("Switch Display") {
                    ForEach(displayLayoutViewModel.displays) { display in
                        Button { AppHaptics.selection(); requestDisplaySwitch(to: display.id) } label: {
                            Label(display.name, systemImage: displayLayoutViewModel.selectedDisplayID == display.id ? "checkmark" : "display")
                        }
                    }
                }
            }
            Button { AppHaptics.selection(); environment.showsStatsOverlay.toggle() } label: {
                Label(environment.showsStatsOverlay ? "Hide Stats" : "Stats", systemImage: "chart.bar")
            }
            Button { AppHaptics.selection(); showsControlsHelp = true } label: {
                Label("Controls & Help", systemImage: "questionmark.circle")
            }
            Divider()
            Button(role: .destructive) { AppHaptics.selection(); onClose() } label: { Label("Disconnect", systemImage: "xmark.circle") }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: "ellipsis").font(.system(size: 18, weight: .regular))
                Text("More").font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(Color.white.opacity(0.82))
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
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { resetModernZoom() }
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
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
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
                .foregroundColor(active ? Self.modernAccent : Color.white.opacity(0.82))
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

    private var hostLockedOverlay: some View {
        let canUnlock = sessionCoordinator.canOfferRemoteUnlock && effectiveSessionMode != .viewOnly
        return ZStack {
            Color.black.opacity(0.76).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.white)
                    Text("Mac is locked")
                        .font(.system(size: 20, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                    Text(canUnlock
                         ? "Enter your Mac login password to unlock remotely."
                         : "Unlock your Mac directly to resume this session.")
                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                    if canUnlock {
                        SecureField("Password", text: $unlockPasswordText)
                            .font(.system(size: 15))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                            .foregroundStyle(.white)
                            .frame(maxWidth: 280)
                            .onSubmit { submitUnlock() }
                        if unlockDidNotTake && !isUnlockSubmitting {
                            Text("The Mac is still locked. Check the password and try again.")
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(.orange)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 280)
                        }
                    }
                    HStack(spacing: 12) {
                        if canUnlock {
                            Button("Unlock") { submitUnlock() }
                                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20)
                                .frame(minHeight: 44)
                                .background(
                                    Color.accentColor.opacity(unlockPasswordText.isEmpty || isUnlockSubmitting ? 0.4 : 1.0),
                                    in: Capsule()
                                )
                                .disabled(unlockPasswordText.isEmpty || isUnlockSubmitting)
                        }
                        Button("Refresh") { sessionCoordinator.sendConnectionProbe() }
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .frame(minHeight: 44)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    Button(onMinimize != nil ? "Back to Macs" : "Disconnect") {
                        (onMinimize ?? onClose)()
                    }
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(minHeight: 44)
                }
                .padding(32)
                .frame(maxWidth: .infinity, minHeight: 320)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .onChangeCompat(of: sessionCoordinator.hostLockState) { newState in
            if newState == .unlockedActiveSession {
                unlockPasswordText = ""
                isUnlockSubmitting = false
                unlockDidNotTake = false
            }
        }
    }

    private func submitUnlock() {
        guard sessionCoordinator.canOfferRemoteUnlock,
              effectiveSessionMode != .viewOnly,
              !unlockPasswordText.isEmpty,
              !isUnlockSubmitting else { return }
        isUnlockSubmitting = true
        unlockDidNotTake = false
        let password = unlockPasswordText
        unlockPasswordText = ""
        sessionCoordinator.sendUnlockPassword(password)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            isUnlockSubmitting = false
            unlockDidNotTake = sessionCoordinator.hostLockState == .lockedOrLoginWindow
        }
    }

    private func captureScreenshot() {
        if let pixelBuffer = rendererVM.latestPixelBuffer {
            do {
                let url = try screenshotService.capture(pixelBuffer: pixelBuffer)
                screenshotStatus = "Screenshot saved: \(url.lastPathComponent)"
            } catch {
                screenshotStatus = "Couldn’t save the screenshot"
            }
        } else {
            screenshotStatus = "No picture to capture yet"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { screenshotStatus = "" }
    }

    @ViewBuilder
    private func videoLayer(viewSize: CGSize) -> some View {
#if canImport(UIKit) && !os(macOS)
        ZStack {
            VideoFrameRendererView(
                pixelBuffer: rendererVM.latestPixelBuffer,
                displayMode: interactionVM.displayMode,
                renderer: rendererVM,
                pictureInPicture: pictureInPicture
            )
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
                    interactionVM.handleDragChanged(
                        translation: DesktopPoint(x: delta.width, y: delta.height),
                        currentViewPoint: DesktopPoint(x: loc.x, y: loc.y)
                    )
                },
                onDragEnded: {
                    interactionVM.handleDragEnded()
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
            Color.black.opacity(0.92).ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "pip.fill")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.white.opacity(0.75))
                Text("Streaming in Picture in Picture")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("Touch controls are paused while the floating window is active.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                Button {
                    AppHaptics.selection()
                    pictureInPicture.stop()
                } label: {
                    Label("Return to full screen", systemImage: "pip.exit")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 42)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(24)
        }
    }

    @ViewBuilder
    private func fullscreenBottomChrome(bottomInset: CGFloat) -> some View {
        if isControlsHidden {
            // Minimal reveal hint: small eye pill anchored to bottom-trailing
            HStack {
                Spacer()
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                        isControlsHidden = false
                    }
                } label: {
                    Image(systemName: "eye")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 44, height: 44)
                        .background(Color.black.opacity(0.22), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show controls")
            }
            .padding(.horizontal, 18)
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
            .padding(.horizontal, 14)
            .padding(.bottom, max(bottomInset, 0) + 12)
            .sheet(isPresented: $isBluetoothStatusPresented) {
                BluetoothInputStatusView(
                    controller: bluetoothInput,
                    onDismiss: { isBluetoothStatusPresented = false }
                )
            }
        }
    }

    /// Everyday controls stay visible; occasional actions use the native menu.
    private var chromePill: some View {
        HStack(spacing: 8) {
            ControlSessionButton(title: "Macs", symbol: "chevron.left", action: onMinimize ?? onClose)

            if displayVMRequiresKeyboard && effectiveSessionMode != .viewOnly {
                ControlSessionButton(title: "Keyboard", symbol: isKeyboardOverlayPresented ? "keyboard.chevron.compact.down" : "keyboard",
                                     isActive: isKeyboardOverlayPresented) {
                    AppHaptics.selection()
                    isKeyboardOverlayPresented.toggle()
                }
            }

            if displayLayoutViewModel.displays.count > 1 {
                Menu {
                    ForEach(displayLayoutViewModel.displays) { display in
                        Button {
                            requestDisplaySwitch(to: display.id)
                        } label: {
                            if displayLayoutViewModel.selectedDisplayID == display.id {
                                Label(display.name, systemImage: "checkmark")
                            } else {
                                Text(display.name)
                            }
                        }
                        .disabled(displayLayoutViewModel.selectedDisplayID == display.id)
                    }
                    Button(multiActive ? "Show one display" : "Show all displays", systemImage: "rectangle.on.rectangle", action: toggleMultiDisplay)
                } label: {
                    ControlSessionLabel(title: "Displays", symbol: "display.2")
                }
                .disabled(displayLayoutViewModel.isSwitchingDisplay)
            }

            if let onOpenApps, sessionCoordinator.negotiatedCapabilities?.supportsAppStreaming == true {
                ControlSessionButton(title: "Apps", symbol: "macwindow") {
                    AppHaptics.selection()
                    onOpenApps()
                }
            }

            // Picture and Tools are submenus: thirteen flat rows were taller than the
            // space above the bar, so the top of the menu (Disconnect) was cut off.
            Menu {
                Menu {
                    displayModeButton(.fitDisplay, label: "Fit Display", systemImage: "rectangle.arrowtriangle.2.inward")
                    displayModeButton(.fillScreen, label: "Fill Screen", systemImage: "rectangle.arrowtriangle.2.outward")
                    Button("Reset zoom", systemImage: "1.magnifyingglass") {
                        viewportZoom = 1
                        viewportOffset = .zero
                    }
                    Button("Take screenshot", systemImage: "camera", action: captureScreenshot)
                } label: { Label("Picture", systemImage: "photo.on.rectangle") }
                if RemotePictureInPictureController.isSupported {
                    Button(
                        pictureInPicture.isActive ? "Exit Picture in Picture" : "Picture in Picture",
                        systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter"
                    ) {
                        AppHaptics.selection()
                        pictureInPicture.toggle()
                    }
                    .disabled(!pictureInPicture.isPossible && !pictureInPicture.isActive)
                }
                if effectiveSessionMode != .viewOnly {
                    Menu {
                        Button("Terminal", systemImage: "terminal") { isTerminalModePresented = true }
                        Button(annotationStore.isVisible ? "Hide annotation" : "Annotate", systemImage: "pencil.tip") {
                            annotationStore.isVisible.toggle()
                        }
                        #if !VAMP_APP_STORE
                        Button("Send clipboard to Mac", systemImage: "doc.on.clipboard") { clipboardSync.pushToHost() }
                        Button("Get clipboard from Mac", systemImage: "arrow.down.doc") { clipboardSync.requestFromHost() }
                        #endif
                    } label: { Label("Tools", systemImage: "wrench.and.screwdriver") }
                }
                Button("Mouse & keyboard", systemImage: "magicmouse") { isBluetoothStatusPresented = true }
                Button(audioRenderer.isMuted ? "Unmute audio" : "Mute audio", systemImage: "speaker.wave.2") { audioRenderer.isMuted.toggle() }
                if environment.showsStatsOverlay {
                    Button(isStatsVisible ? "Hide stats" : "Show stats", systemImage: "gauge.with.dots.needle.67percent") {
                        isStatsVisible.toggle()
                    }
                }
                Button("Hide controls", systemImage: "eye.slash") {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { isControlsHidden = true }
                }
                Button("Controls & help", systemImage: "questionmark.circle") {
                    AppHaptics.selection()
                    sessionTipSeen = true
                    showsControlsHelp = true
                }
                Divider()
                Button("Disconnect", systemImage: "xmark.circle", role: .destructive, action: onClose)
            } label: {
                ControlSessionLabel(title: "More", symbol: "ellipsis")
            }
        }
        .padding(8)
        .frame(maxWidth: 420)
        .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .controlGlass(radius: 30)
        .environment(\.colorScheme, .dark)
        .tint(.white)
    }

    private var chromeDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.18))
            .frame(width: 1, height: 22)
            .padding(.horizontal, 6)
    }

    @ViewBuilder
    private func chromeIconButton(
        systemName: String,
        isActive: Bool = false,
        isDimmed: Bool = false,
        accent: Color = .white,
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
        if isDimmed { return .white.opacity(0.38) }
        if isActive { return accent }
        return .white.opacity(0.82)
    }

    private var displayVMRequiresKeyboard: Bool {
        switch sessionCoordinator.phase {
        case .receiving, .waitingForMedia:
            return true
        default:
            return false
        }
    }

    private func requestDisplaySwitch(to displayID: String) {
        guard let sessionID = sessionCoordinator.activeSessionID else { return }
        guard sessionCoordinator.phase == .receiving || sessionCoordinator.phase == .waitingForMedia else { return }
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
                                .foregroundStyle(.white.opacity(0.3))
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
                            .background(Color.white.opacity(0.08), in: Circle())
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
        .background(Color.black.opacity(0.62))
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
/// Reports the safe area insets of the window region this view covers, and reports again whenever
/// UIKit changes them: a foldable switching panels, a rotation, or a resize. `safeAreaInsets` uses
/// physical edges, so left and right are resolved to leading and trailing with this view's own
/// layout direction, and each edge keeps its own value.
private struct MirrorSafeAreaInsetsReader: UIViewRepresentable {
    @Binding var insets: EdgeInsets

    func makeUIView(context: Context) -> InsetsView {
        let view = InsetsView()
        view.onChange = { value in if insets != value { insets = value } }
        return view
    }

    func updateUIView(_ view: InsetsView, context: Context) {
        view.onChange = { value in if insets != value { insets = value } }
    }

    final class InsetsView: UIView {
        var onChange: ((EdgeInsets) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        private func report() {
            let i = safeAreaInsets
            let isRightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let value = EdgeInsets(top: i.top, leading: isRightToLeft ? i.right : i.left,
                                   bottom: i.bottom, trailing: isRightToLeft ? i.left : i.right)
            DispatchQueue.main.async { [weak self] in self?.onChange?(value) }
        }
    }
}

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

