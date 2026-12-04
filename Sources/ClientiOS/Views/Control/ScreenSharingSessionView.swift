#if canImport(UIKit)
import AVFoundation
import CoreGraphics
import CoreVideo
import ScreenSharingRFB
import SharedModels
import SharedUtilities
import SwiftUI
import UIKit

/// Adapter bridging `BluetoothInputController` (GCKeyboard / GCMouse) into `RFBClientSession`.
@MainActor
final class ScreenSharingBluetoothSink: RemotePointerInputSink {
    weak var session: RFBClientSession?

    init(session: RFBClientSession) {
        self.session = session
    }

    func sendPointerButton(_ button: MouseButton, action: ButtonAction) {
        guard let session else { return }
        let mask: UInt8
        switch button {
        case .left: mask = RFBMouseButtonMask.left
        case .right: mask = RFBMouseButtonMask.right
        case .middle: mask = RFBMouseButtonMask.middle
        }
        session.setPointerButton(mask, down: action == .down)
    }

    func sendScrollInput(deltaX: Double, deltaY: Double) {
        session?.sendScroll(deltaX: deltaX, deltaY: deltaY)
    }

    func sendKey(keyCode: UInt16, action: KeyAction, modifiers: KeyboardModifierFlags) {
        session?.sendMacKey(keyCode: keyCode, action: action, modifiers: modifiers)
    }
}

/// High-performance framebuffer canvas backed by `AVSampleBufferDisplayLayer` (via
/// `VideoDisplayUIView`) so built-in macOS Screen Sharing gets native Picture in Picture
/// parity with Vamp Sync sessions.
struct ScreenSharingCanvasView: UIViewRepresentable {
    let frameImage: CGImage?
    let fillScreen: Bool
    var pictureInPicture: RemotePictureInPictureController? = nil
    var isPaused: Bool = false

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> VideoDisplayUIView {
        let view = VideoDisplayUIView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.updateDisplayMode(fillScreen ? .fillScreen : .fitDisplay)
        context.coordinator.pictureInPicture = pictureInPicture
        pictureInPicture?.attach(to: view)
        if !isPaused, let frameImage {
            context.coordinator.render(frameImage, into: view)
        }
        return view
    }

    func updateUIView(_ uiView: VideoDisplayUIView, context: Context) {
        context.coordinator.pictureInPicture = pictureInPicture
        let mode: DisplayMappingEngine.DisplayMode = fillScreen ? .fillScreen : .fitDisplay
        if pictureInPicture?.isOwningLayer(uiView.layer as! AVSampleBufferDisplayLayer) != true {
            uiView.updateDisplayMode(mode)
        }
        pictureInPicture?.attach(to: uiView)
        guard !isPaused else { return }
        if let frameImage {
            context.coordinator.render(frameImage, into: uiView)
        } else {
            uiView.display(pixelBuffer: nil)
        }
    }

    static func dismantleUIView(_ uiView: VideoDisplayUIView, coordinator: Coordinator) {
        if let pip = coordinator.pictureInPicture,
           let layer = uiView.layer as? AVSampleBufferDisplayLayer,
           pip.isOwningLayer(layer) {
            pip.preserveActiveView(uiView, cancellable: nil)
            return
        }
        uiView.display(pixelBuffer: nil)
    }

    final class Coordinator {
        weak var pictureInPicture: RemotePictureInPictureController?
        private var pool: CVPixelBufferPool?
        private var poolSize: (width: Int, height: Int) = (0, 0)
        private weak var lastRenderedImage: CGImage?

        func render(_ image: CGImage, into view: VideoDisplayUIView) {
            // Avoid re-blitting the exact same CGImage on unrelated SwiftUI updates.
            if lastRenderedImage === image { return }
            lastRenderedImage = image
            guard let buffer = makePixelBuffer(from: image) else { return }
            view.display(pixelBuffer: buffer)
        }

        private func makePixelBuffer(from image: CGImage) -> CVPixelBuffer? {
            let width = image.width
            let height = image.height
            guard width > 0, height > 0 else { return nil }
            if pool == nil || poolSize.width != width || poolSize.height != height {
                let attrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferCGImageCompatibilityKey as String: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary
                ]
                var created: CVPixelBufferPool?
                CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &created)
                pool = created
                poolSize = (width, height)
            }
            guard let pool else { return nil }
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess,
                  let buffer = pixelBuffer else { return nil }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: bitmapInfo
            ) else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            return buffer
        }
    }
}

/// Interactive fullscreen view for built-in macOS Screen Sharing (RFB / VNC) sessions.
/// Supports direct touch, trackpad mode, pinch-to-zoom, iPad hardware keyboard/mouse,
/// Apple Pencil, Mac shortcuts, on-device voice dictation, clipboard sync, multi-display
/// switching, and iPhone Duo half-folded laptop deck mode.
struct ScreenSharingSessionView: View {
    let host: SavedScreenSharingHost
    let connectHostname: String
    let connectPort: UInt16
    let initialCredentials: RFBCredentials
    let onUpdateCredentials: (SavedScreenSharingHost, String) -> Void
    let onConnected: (UUID) -> Void
    let onThumbnail: (CGImage) -> Void
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("client.clipboard.enabled") private var clipboardEnabled = true
    @AppStorage("client.screensharing.inputMode") private var storedInputMode = InputMode.direct.rawValue
    @AppStorage("control.duo.deckLearned") private var deckLearned = false
    @AppStorage("client.security.appLockEnabled") private var appLockEnabled = false
    @AppStorage(PictureInPicturePreferences.autoStartKey) private var autoStartPiP = true
    @AppStorage(ControlGuidanceKeys.screenSharingTipSeen) private var screenSharingTipSeen = false

    @StateObject private var session = RFBClientSession()
    @StateObject private var bluetoothInput = BluetoothInputController()
    @StateObject private var dictation = VoiceDictationService()
    @StateObject private var pictureInPicture = RemotePictureInPictureController()
    @State private var isPiPPaused = false
    @State private var showsControlsHelp = false
    @State private var showsFullGuide = false

    @State private var activeCredentials: RFBCredentials
    @State private var currentHost: SavedScreenSharingHost
    @State private var bluetoothSink: ScreenSharingBluetoothSink?
    @State private var sshTunnelForwarder: SSHTunnelForwarder?
    @State private var sshTunnelStatus: String?
    @State private var sshTunnelError: String?
    @State private var showsKeyboard = false
    @State private var showsShortcuts = false
    @State private var adjustsViewport = false
    @State private var controlsHidden = false
    @State private var fillScreen = false
    @State private var showsStats = false
    @State private var showsBluetoothStatus = false
    @State private var showsCredentialsEditor = false
    @State private var viewportZoom: CGFloat = 1
    @State private var viewportOffset: CGSize = .zero
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var fold: ControlFold?
    @State private var lastHoverPoint: CGPoint?
    @State private var didMarkConnected = false

    private enum InputMode: String, CaseIterable {
        case direct
        case trackpad
    }

    private var inputMode: InputMode {
        InputMode(rawValue: storedInputMode) ?? .direct
    }

    init(
        host: SavedScreenSharingHost,
        connectHostname: String,
        connectPort: UInt16,
        credentials: RFBCredentials,
        onUpdateCredentials: @escaping (SavedScreenSharingHost, String) -> Void,
        onConnected: @escaping (UUID) -> Void,
        onThumbnail: @escaping (CGImage) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.host = host
        self.connectHostname = connectHostname
        self.connectPort = connectPort
        self.initialCredentials = credentials
        self.onUpdateCredentials = onUpdateCredentials
        self.onConnected = onConnected
        self.onThumbnail = onThumbnail
        self.onClose = onClose
        _activeCredentials = State(initialValue: credentials)
        _currentHost = State(initialValue: host)
    }

    private var isConnected: Bool {
        if case .connected = session.state { return true }
        return false
    }

    private var routeLabel: String {
        if currentHost.usesSSHTunnel { return "ssh tunnel" }
        if currentHost.isTailscale { return "tailscale" }
        if currentHost.isLoopbackTunnel { return "tunnel" }
        return "local"
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()

                if let fold, fold.isHalfOpen, isConnected {
                    duoDeckContent(viewSize: proxy.size, fold: fold)
                } else {
                    standardContent(viewSize: proxy.size, safeAreaInsets: proxy.safeAreaInsets)
                }
            }
            .background { ControlHingeReader(fold: $fold) }
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: fold?.isHalfOpen)
        }
        .statusBarHidden(controlsHidden)
        .task {
            let sink = ScreenSharingBluetoothSink(session: session)
            bluetoothSink = sink
            bluetoothInput.sink = sink
            bluetoothInput.startObserving()

            session.onRemoteClipboard = { [self] text in
                guard clipboardEnabled else { return }
                UIPasteboard.general.string = text
                showToast("Copied from Mac")
            }
            session.onBell = {
                AppHaptics.impact(.light)
            }
            dictation.onText = { [weak session] text in
                session?.sendText(text)
            }
            pictureInPicture.onPauseStateChanged = { paused in
                isPiPPaused = paused
                if !paused && isConnected {
                    session.requestFullRefresh()
                }
            }
            pictureInPicture.onDidStop = {
                if UIApplication.shared.applicationState == .background {
                    session.disconnect()
                }
            }

            await startConnection()
        }
        .task(id: isConnected) {
            guard isConnected else { return }
            while !Task.isCancelled && isConnected {
                if let frame = session.latestFrame {
                    onThumbnail(frame)
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onChange(of: session.state) { _, newState in
            if case .connected = newState, !didMarkConnected {
                didMarkConnected = true
                onConnected(currentHost.id)
                AppHaptics.selection()
            }
            syncPiPEligibility()
        }
        .onChange(of: session.latestFrame != nil) { _, _ in
            syncPiPEligibility()
            pictureInPicture.notifyPlaybackStateChanged()
        }
        .onChange(of: autoStartPiP) { _, _ in
            syncPiPEligibility()
        }
        .onChange(of: appLockEnabled) { _, _ in
            syncPiPEligibility()
        }
        .onChange(of: pictureInPicture.lastErrorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            showToast(message)
            pictureInPicture.lastErrorMessage = nil
        }
        .onChange(of: showsKeyboard || pictureInPicture.isActive || showsControlsHelp || showsFullGuide) { _, paused in
            bluetoothInput.sink = paused ? nil : bluetoothSink
        }
        .onChange(of: fold?.isHalfOpen) { _, halfOpen in
            if halfOpen == true { deckLearned = true }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && isConnected {
                session.requestFullRefresh()
            }
        }
        .onDisappear {
            pictureInPicture.detach()
            toastTask?.cancel()
            if dictation.isRecording { dictation.stop() }
            bluetoothInput.stopObserving()
            if let frame = session.latestFrame {
                onThumbnail(frame)
            }
            session.disconnect()
            sshTunnelForwarder?.stop()
            sshTunnelForwarder = nil
        }
        .sheet(isPresented: $showsBluetoothStatus) {
            BluetoothInputStatusView(controller: bluetoothInput) { showsBluetoothStatus = false }
        }
        .sheet(isPresented: $showsControlsHelp) {
            ScreenSharingControlsSheet(
                isTrackpadMode: inputMode == .trackpad,
                isViewOnly: session.isViewOnly,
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
        .sheet(isPresented: $showsCredentialsEditor) {
            ScreenSharingCredentialsSheet(
                host: currentHost,
                initialPassword: activeCredentials.password
            ) { updatedHost, newPassword in
                currentHost = updatedHost
                activeCredentials = RFBCredentials(
                    authMode: updatedHost.authMode,
                    username: updatedHost.username,
                    password: newPassword
                )
                onUpdateCredentials(updatedHost, newPassword)
                showsCredentialsEditor = false
                Task { await startConnection() }
            }
            .presentationSizing(.form)
        }
    }

    // MARK: - Standard Fullscreen Layout

    @ViewBuilder
    private func standardContent(viewSize: CGSize, safeAreaInsets: EdgeInsets) -> some View {
        ZStack {
            if isConnected {
                desktopSurface(in: viewSize)
            } else {
                connectionOverlay
            }
        }
        .overlay(alignment: .top) {
            topOverlays(safeAreaTop: safeAreaInsets.top)
        }
        .overlay(alignment: .bottom) {
            if isConnected {
                bottomOverlay(safeAreaBottom: safeAreaInsets.bottom)
            }
        }
    }

    // MARK: - iPhone Duo Half-Folded Laptop Deck

    private func duoDeckContent(viewSize: CGSize, fold: ControlFold) -> some View {
        let topHeight = max(fold.crease - ControlFold.gutter, 140)
        let bottomTop = fold.crease + ControlFold.gutter
        let bottomHeight = max(viewSize.height - bottomTop, 160)

        return VStack(spacing: 0) {
            // Upper display: the Mac's screen above the crease
            desktopSurface(in: CGSize(width: viewSize.width, height: topHeight))
                .frame(width: viewSize.width, height: topHeight)
                .clipped()

            Spacer().frame(height: ControlFold.gutter * 2)

            // Lower deck: interactive trackpad + Mac shortcut chips + dock
            VStack(spacing: 10) {
                shortcutStrip
                trackpadDeckSurface
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsKeyboard {
                    keyboardOverlay
                } else {
                    controlDock
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            .frame(width: viewSize.width, height: bottomHeight)
            .background(Color(white: 0.08))
        }
    }

    private func syncPiPEligibility() {
        pictureInPicture.updateAutoStartEligibility(
            userPreferenceEnabled: autoStartPiP && isConnected,
            appLockEnabled: appLockEnabled,
            hostLocked: !isConnected,
            hasDecodedFrame: session.latestFrame != nil && isConnected
        )
    }

    // MARK: - Live Desktop Surface & Gestures

    private func desktopSurface(in containerSize: CGSize) -> some View {
        let pictureRect = fittedPictureRect(in: containerSize)
        return ZStack {
            ScreenSharingCanvasView(
                frameImage: session.latestFrame,
                fillScreen: fillScreen,
                pictureInPicture: pictureInPicture,
                isPaused: isPiPPaused
            )
                .scaleEffect(viewportZoom, anchor: .center)
                .offset(viewportOffset)
                .frame(width: containerSize.width, height: containerSize.height)

            if let cursorImage = session.cursorImage, !pictureInPicture.isActive {
                remoteCursorView(cursorImage: cursorImage, pictureRect: pictureRect, containerSize: containerSize)
                    .allowsHitTesting(false)
            }

            if pictureInPicture.isActive {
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
            } else if inputMode == .direct || adjustsViewport {
                AppStreamGestureView(
                    allowsViewportAdjustment: adjustsViewport,
                    viewportZoom: viewportZoom,
                    viewportOffset: viewportOffset,
                    viewSize: containerSize,
                    onTap: { pt in
                        guard let norm = normalizedPoint(pt, in: pictureRect) else { return }
                        session.sendClickNormalized(x: norm.x, y: norm.y, buttonMask: RFBMouseButtonMask.left)
                    },
                    onDoubleTap: { pt in
                        guard let norm = normalizedPoint(pt, in: pictureRect) else { return }
                        session.sendClickNormalized(x: norm.x, y: norm.y, buttonMask: RFBMouseButtonMask.left)
                        session.sendClickNormalized(x: norm.x, y: norm.y, buttonMask: RFBMouseButtonMask.left)
                    },
                    onRightClick: { pt in
                        guard let norm = normalizedPoint(pt, in: pictureRect) else { return }
                        session.sendClickNormalized(x: norm.x, y: norm.y, buttonMask: RFBMouseButtonMask.right)
                    },
                    onMiddleClick: { pt in
                        guard let norm = normalizedPoint(pt, in: pictureRect) else { return }
                        session.sendClickNormalized(x: norm.x, y: norm.y, buttonMask: RFBMouseButtonMask.middle)
                    },
                    onPointerMove: { pt in
                        guard let norm = normalizedPoint(pt, in: pictureRect) else { return }
                        session.sendPointerNormalized(x: norm.x, y: norm.y)
                    },
                    onPointerEnded: {},
                    onScroll: { dx, dy in
                        session.sendScroll(deltaX: dx * 0.25, deltaY: dy * 0.25)
                    },
                    onViewportPan: { delta in
                        viewportOffset = clampedViewportOffset(
                            CGSize(width: viewportOffset.width + delta.width, height: viewportOffset.height + delta.height),
                            zoom: viewportZoom,
                            in: containerSize
                        )
                    },
                    onPinchChanged: { scale, _ in
                        let nextZoom = min(max(viewportZoom * scale, 1.0), 4.0)
                        viewportZoom = nextZoom
                        viewportOffset = clampedViewportOffset(viewportOffset, zoom: nextZoom, in: containerSize)
                    },
                    onPinchEnded: {
                        if viewportZoom < 1.05 {
                            viewportZoom = 1.0
                            viewportOffset = .zero
                        }
                    },
                    onLongPress: { pt in
                        guard let norm = normalizedPoint(pt, in: pictureRect) else { return }
                        AppHaptics.impact(.medium)
                        session.sendPointerNormalized(x: norm.x, y: norm.y, buttonMask: RFBMouseButtonMask.left)
                    },
                    onLongPressEnded: {
                        session.setPointerButton(RFBMouseButtonMask.left, down: false)
                    },
                    onHoverDelta: { dx, dy in
                        session.sendPointerDelta(
                            dx: dx * bluetoothInput.mouseSensitivity * 1.4,
                            dy: dy * bluetoothInput.mouseSensitivity * 1.4
                        )
                    }
                )
            } else {
                // Relative trackpad overlay directly over the display
                ScreenSharingTrackpadOverlay(
                    sensitivity: bluetoothInput.mouseSensitivity,
                    onMoveDelta: { dx, dy in
                        session.sendPointerDelta(dx: dx, dy: dy)
                    },
                    onLeftClick: {
                        session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
                    },
                    onDoubleClick: {
                        session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
                        session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
                    },
                    onRightClick: {
                        session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.right)
                    },
                    onScroll: { dx, dy in
                        session.sendScroll(deltaX: dx * 0.25, deltaY: dy * 0.25)
                    },
                    onDragStart: {
                        AppHaptics.impact(.medium)
                        session.setPointerButton(RFBMouseButtonMask.left, down: true)
                    },
                    onDragEnd: {
                        session.setPointerButton(RFBMouseButtonMask.left, down: false)
                    }
                )
            }
        }
    }

    private var trackpadDeckSurface: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                }

            VStack(spacing: 4) {
                Image(systemName: "hand.draw")
                    .font(.title3.weight(.light))
                    .foregroundStyle(.white.opacity(0.32))
                Text("Trackpad · 1-finger move · 2-finger scroll & right-click")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.38))
            }
            .allowsHitTesting(false)

            ScreenSharingTrackpadOverlay(
                sensitivity: bluetoothInput.mouseSensitivity,
                onMoveDelta: { dx, dy in session.sendPointerDelta(dx: dx, dy: dy) },
                onLeftClick: { session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left) },
                onDoubleClick: {
                    session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
                    session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
                },
                onRightClick: { session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.right) },
                onScroll: { dx, dy in session.sendScroll(deltaX: dx * 0.25, deltaY: dy * 0.25) },
                onDragStart: {
                    AppHaptics.impact(.medium)
                    session.setPointerButton(RFBMouseButtonMask.left, down: true)
                },
                onDragEnd: { session.setPointerButton(RFBMouseButtonMask.left, down: false) }
            )
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    // MARK: - Top Overlays (Display Switcher, Stats, Toast)

    private func topOverlays(safeAreaTop: CGFloat) -> some View {
        VStack(spacing: 8) {
            if isConnected && !controlsHidden {
                HStack(spacing: 8) {
                    if session.screens.count > 1 {
                        displaySwitcherBar
                    }
                    if showsStats {
                        statsPill
                    }
                    if session.isViewOnly {
                        Text("VIEW ONLY")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
            }

            if dictation.isRecording {
                HStack(spacing: 8) {
                    Circle().fill(ControlDesign.primary).frame(width: 8, height: 8)
                    Text(dictation.transcript.isEmpty ? "Listening…" : dictation.transcript)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Button("Send") { dictation.stop() }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(ControlDesign.primary, in: Capsule())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
            }

            if let toastMessage {
                Text(toastMessage)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.75), in: Capsule())
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .padding(.top, max(safeAreaTop, 12) + 6)
        .padding(.horizontal, 16)
    }

    private var displaySwitcherBar: some View {
        HStack(spacing: 4) {
            displayChip(title: "All", isSelected: session.selectedScreenID == nil) {
                session.selectScreen(nil)
            }
            ForEach(Array(session.screens.enumerated()), id: \.element.id) { index, screen in
                displayChip(title: "Display \(index + 1)", isSelected: session.selectedScreenID == screen.id) {
                    session.selectScreen(screen.id)
                }
            }
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func displayChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(isSelected ? .black : .white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isSelected ? Color.white : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var statsPill: some View {
        let res = "\(session.stats.width)×\(session.stats.height)"
        let fps = String(format: "%.0f fps", session.stats.fps)
        let rate = session.stats.kbps >= 1000
            ? String(format: "%.1f Mbps", session.stats.kbps / 1000)
            : String(format: "%.0f kbps", session.stats.kbps)
        return Text("VNC · \(routeLabel.uppercased()) · \(res) · \(fps) · \(rate)")
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.68), in: Capsule())
    }

    // MARK: - Bottom Dock & Keyboard

    @ViewBuilder
    private func bottomOverlay(safeAreaBottom: CGFloat) -> some View {
        VStack(spacing: 8) {
            if showsKeyboard {
                keyboardOverlay
            } else if controlsHidden {
                HStack {
                    Spacer()
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { controlsHidden = false }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show controls")
                }
                .padding(.horizontal, 16)
                .padding(.bottom, max(safeAreaBottom, 12))
            } else {
                if showsShortcuts {
                    shortcutStrip
                        .padding(.horizontal, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if adjustsViewport {
                    HStack(spacing: 12) {
                        Text("Pinch to zoom · Drag to pan")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.85))
                        if viewportZoom > 1.01 || viewportOffset != .zero {
                            Button("Reset") {
                                withAnimation(.snappy) {
                                    viewportZoom = 1.0
                                    viewportOffset = .zero
                                }
                            }
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.18), in: Capsule())
                        }
                        Button("Done") { adjustsViewport = false }
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.white, in: Capsule())
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                #if !SCREENSHOTS
                if !screenSharingTipSeen && !pictureInPicture.isActive && !adjustsViewport && !showsShortcuts {
                    ScreenSharingQuickTipBanner(
                        isTrackpadMode: inputMode == .trackpad,
                        onOpenControls: {
                            withAnimation(reduceMotion ? nil : .snappy) { screenSharingTipSeen = true }
                            showsControlsHelp = true
                        },
                        onDismiss: {
                            withAnimation(reduceMotion ? nil : .snappy) { screenSharingTipSeen = true }
                        }
                    )
                    .padding(.horizontal, 12)
                }
                #endif
                controlDock
                    .padding(.horizontal, 12)
                    .padding(.bottom, max(safeAreaBottom, 10))
            }
        }
    }

    private var controlDock: some View {
        HStack(spacing: 4) {
            dockButton(symbol: "chevron.left", title: "Macs", tint: ControlDesign.endInk) {
                onClose()
            }

            Divider().frame(height: 20).overlay(Color.white.opacity(0.16))

            dockIconButton(
                symbol: inputMode == .direct ? "hand.tap" : "rectangle.and.hand.point.up.left",
                label: inputMode == .direct ? "Direct Touch" : "Trackpad",
                isActive: inputMode == .trackpad
            ) {
                AppHaptics.selection()
                storedInputMode = (inputMode == .direct ? InputMode.trackpad : InputMode.direct).rawValue
                showToast(inputMode == .direct ? "Direct Touch mode" : "Trackpad mode")
            }

            dockIconButton(symbol: "keyboard", label: "Keyboard", isActive: showsKeyboard) {
                AppHaptics.selection()
                showsShortcuts = false
                showsKeyboard.toggle()
            }

            dockIconButton(symbol: "command", label: "Mac Shortcuts", isActive: showsShortcuts) {
                AppHaptics.selection()
                withAnimation(.snappy(duration: 0.2)) { showsShortcuts.toggle() }
            }

            dockIconButton(
                symbol: dictation.isRecording ? "mic.fill" : "mic",
                label: "Voice Dictation",
                isActive: dictation.isRecording
            ) {
                AppHaptics.selection()
                dictation.toggle()
            }

            dockIconButton(
                symbol: "arrow.up.left.and.arrow.down.right",
                label: "Zoom & Pan",
                isActive: adjustsViewport
            ) {
                AppHaptics.selection()
                adjustsViewport.toggle()
            }

            Menu {
                Section("Screen Sharing · \(currentHost.displayName)") {
                    Button {
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            session.sendClipboard(text)
                            showToast("Sent clipboard to Mac")
                        } else {
                            showToast("Clipboard is empty")
                        }
                    } label: {
                        Label("Send Clipboard to Mac", systemImage: "doc.on.clipboard")
                    }

                    Button {
                        session.requestFullRefresh()
                        showToast("Refreshing screen")
                    } label: {
                        Label("Refresh Screen", systemImage: "arrow.clockwise")
                    }
                }

                Section("Display & Quality") {
                    Picker("Quality", selection: $session.qualityMode) {
                        Text("Sharp (Uncapped)").tag(RFBQualityMode.sharp)
                        Text("Balanced").tag(RFBQualityMode.balanced)
                        Text("Low Bandwidth").tag(RFBQualityMode.lowBandwidth)
                    }

                    Button {
                        fillScreen.toggle()
                    } label: {
                        Label(fillScreen ? "Fit Entire Screen" : "Fill Screen", systemImage: fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }

                    if RemotePictureInPictureController.isSupported {
                        Button {
                            AppHaptics.selection()
                            pictureInPicture.toggle()
                        } label: {
                            Label(
                                pictureInPicture.isActive ? "Exit Picture in Picture" : "Picture in Picture",
                                systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter"
                            )
                        }
                        .disabled(!pictureInPicture.isPossible && !pictureInPicture.isActive)
                    }

                    Button {
                        session.isViewOnly.toggle()
                    } label: {
                        Label(session.isViewOnly ? "Enable Control" : "View Only", systemImage: session.isViewOnly ? "hand.tap" : "eye")
                    }

                    Button {
                        showsStats.toggle()
                    } label: {
                        Label(showsStats ? "Hide Stats" : "Show Stats", systemImage: "chart.bar")
                    }
                }

                Section("Hardware & Controls") {
                    Button {
                        showsBluetoothStatus = true
                    } label: {
                        Label("Keyboard & Mouse", systemImage: "keyboard.badge.ellipsis")
                    }

                    Button {
                        withAnimation(.snappy(duration: 0.2)) { controlsHidden = true }
                    } label: {
                        Label("Hide Toolbar", systemImage: "eye.slash")
                    }

                    Button {
                        AppHaptics.selection()
                        screenSharingTipSeen = true
                        showsControlsHelp = true
                    } label: {
                        Label("Controls & Help", systemImage: "questionmark.circle")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
            }
            .accessibilityLabel("More options")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7) }
    }

    private func dockButton(symbol: String, title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.caption.weight(.bold))
                Text(title).font(.system(size: 12, weight: .semibold, design: .monospaced))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .frame(height: 36)
        }
        .buttonStyle(.plain)
    }

    private func dockIconButton(symbol: String, label: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isActive ? .black : .white)
                .frame(width: 36, height: 36)
                .background(isActive ? Color.white : Color.clear, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var shortcutStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                macShortcutChip("Mission Control", icon: "macwindow.on.rectangle") {
                    session.sendKeyCombo(keySym: RFBKeySymMapper.upArrow, modifiers: [RFBKeySymMapper.controlLeft])
                }
                macShortcutChip("Spotlight", icon: "magnifyingglass") {
                    session.sendKeyCombo(keySym: 0x20, modifiers: [RFBKeySymMapper.commandLeft])
                }
                macShortcutChip("Switch Apps", icon: "square.stack") {
                    session.sendKeyCombo(keySym: RFBKeySymMapper.tab, modifiers: [RFBKeySymMapper.commandLeft])
                }
                macShortcutChip("Copy", icon: "doc.on.doc") {
                    session.sendKeyCombo(keySym: 0x63, modifiers: [RFBKeySymMapper.commandLeft])
                }
                macShortcutChip("Paste", icon: "doc.on.clipboard") {
                    session.sendKeyCombo(keySym: 0x76, modifiers: [RFBKeySymMapper.commandLeft])
                }
                macShortcutChip("Undo", icon: "arrow.uturn.backward") {
                    session.sendKeyCombo(keySym: 0x7A, modifiers: [RFBKeySymMapper.commandLeft])
                }
                macShortcutChip("Esc", icon: "escape") {
                    session.sendKeyCombo(keySym: RFBKeySymMapper.escape)
                }
                macShortcutChip("Lock Mac", icon: "lock") {
                    session.sendKeyCombo(
                        keySym: 0x71,
                        modifiers: [RFBKeySymMapper.controlLeft, RFBKeySymMapper.commandLeft]
                    )
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private func macShortcutChip(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.caption2.weight(.semibold))
                Text(title).font(.system(size: 11, weight: .semibold, design: .monospaced))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6) }
        }
        .buttonStyle(.plain)
    }

    private var keyboardOverlay: some View {
        AppStreamKeyboardOverlayView(
            mode: .standard,
            isInputEnabled: isConnected && !session.isViewOnly,
            onText: { text in
                session.sendText(text)
            },
            onKey: { keyCode, modifiers in
                session.sendMacKeyTap(keyCode: keyCode, modifiers: modifiers)
            },
            onDismiss: {
                showsKeyboard = false
            }
        )
    }

    // MARK: - Connecting / Error State

    private var connectionOverlay: some View {
        VStack(spacing: 18) {
            if let sshTunnelError {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(ControlDesign.caution)
                Text("SSH Tunnel Failed")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(sshTunnelError)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.76))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                HStack(spacing: 12) {
                    Button("Try Again") {
                        Task { await startConnection() }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(ControlDesign.primary, in: Capsule())

                    Button("Back to Macs", action: onClose)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
            } else {
                switch session.state {
                case .connecting, .authenticating, .disconnected:
                    ProgressView()
                        .scaleEffect(1.2)
                        .tint(.white)
                    Text(sshTunnelStatus ?? (session.state == .authenticating ? "Signing in to \(currentHost.displayName)…" : "Connecting to \(currentHost.displayName)…"))
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("\(connectHostname):\(connectPort) · \(currentHost.usesSSHTunnel ? "SSH Tunnel → RFB" : "Screen Sharing (RFB)")")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.62))
                    Button("Cancel") { onClose() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.14), in: Capsule())
                        .padding(.top, 6)

                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 38, weight: .light))
                        .foregroundStyle(ControlDesign.caution)
                    Text("Couldn’t connect to \(currentHost.displayName)")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.76))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                    HStack(spacing: 12) {
                        Button("Edit Credentials") {
                            showsCredentialsEditor = true
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.14), in: Capsule())

                        Button("Try Again") {
                            Task { await startConnection() }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(ControlDesign.primary, in: Capsule())
                    }
                    .padding(.top, 4)

                    Button("Back to Macs", action: onClose)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .padding(.top, 4)

                case .connected:
                    EmptyView()
                }
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ControlDesign.canvas.ignoresSafeArea())
    }

    private func startConnection() async {
        sshTunnelError = nil
        sshTunnelStatus = nil
        sshTunnelForwarder?.stop()
        sshTunnelForwarder = nil

        if let tunnel = currentHost.sshTunnel, tunnel.enabled {
            sshTunnelStatus = "Opening SSH tunnel to \(tunnel.sshHost)…"
            let sshPassword = SSHTunnelKeyStore.loadSSHPassword(for: currentHost.id)
            let forwarder = SSHTunnelForwarder(config: tunnel, sshPassword: sshPassword)
            sshTunnelForwarder = forwarder
            do {
                let localPort = try await forwarder.start()
                sshTunnelStatus = nil
                session.connect(
                    host: "127.0.0.1",
                    port: localPort,
                    credentials: activeCredentials,
                    viewOnly: currentHost.viewOnly
                )
            } catch {
                sshTunnelStatus = nil
                sshTunnelError = error.localizedDescription
                forwarder.stop()
                sshTunnelForwarder = nil
            }
        } else {
            session.connect(
                host: connectHostname,
                port: connectPort,
                credentials: activeCredentials,
                viewOnly: currentHost.viewOnly
            )
        }
    }

    // MARK: - Coordinate Mapping & Helpers

    @ViewBuilder
    private func remoteCursorView(cursorImage: CGImage, pictureRect: CGRect, containerSize: CGSize) -> some View {
        let visible = session.visibleDesktopRect
        if visible.width > 0 && visible.height > 0 {
            let scaleX = pictureRect.width / visible.width
            let scaleY = pictureRect.height / visible.height
            let localX = pictureRect.minX + (session.pointerPosition.x - visible.minX) * scaleX
            let localY = pictureRect.minY + (session.pointerPosition.y - visible.minY) * scaleY
            let cursorW = max(CGFloat(cursorImage.width) * scaleX, 14)
            let cursorH = max(CGFloat(cursorImage.height) * scaleY, 14)
            let hotX = session.cursorHotspot.x * scaleX
            let hotY = session.cursorHotspot.y * scaleY

            Image(decorative: cursorImage, scale: 1)
                .resizable()
                .frame(width: cursorW, height: cursorH)
                .position(
                    x: localX - hotX + cursorW / 2,
                    y: localY - hotY + cursorH / 2
                )
                .scaleEffect(viewportZoom, anchor: .center)
                .offset(viewportOffset)
                .frame(width: containerSize.width, height: containerSize.height)
                .clipped()
        }
    }

    private func fittedPictureRect(in container: CGSize) -> CGRect {
        let visible = session.visibleDesktopRect.size
        guard visible.width > 0, visible.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scaleX = container.width / visible.width
        let scaleY = container.height / visible.height
        let scale = fillScreen ? max(scaleX, scaleY) : min(scaleX, scaleY)
        let w = visible.width * scale
        let h = visible.height * scale
        return CGRect(
            x: (container.width - w) / 2,
            y: (container.height - h) / 2,
            width: w,
            height: h
        )
    }

    private func normalizedPoint(_ point: CGPoint, in pictureRect: CGRect) -> CGPoint? {
        guard pictureRect.width > 0, pictureRect.height > 0 else { return nil }
        let nx = (point.x - pictureRect.minX) / pictureRect.width
        let ny = (point.y - pictureRect.minY) / pictureRect.height
        return CGPoint(x: min(max(nx, 0), 1), y: min(max(ny, 0), 1))
    }

    private func clampedViewportOffset(_ proposed: CGSize, zoom: CGFloat, in container: CGSize) -> CGSize {
        guard zoom > 1 else { return .zero }
        let maxX = container.width * (zoom - 1) / 2
        let maxY = container.height * (zoom - 1) / 2
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.snappy(duration: 0.2)) { toastMessage = text }
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { toastMessage = nil }
        }
    }
}

/// Relative trackpad gesture surface for Screen Sharing (used both in Trackpad mode and Duo laptop deck).
private struct ScreenSharingTrackpadOverlay: UIViewRepresentable {
    var sensitivity: Double
    var onMoveDelta: (Double, Double) -> Void
    var onLeftClick: () -> Void
    var onDoubleClick: () -> Void
    var onRightClick: () -> Void
    var onScroll: (Double, Double) -> Void
    var onDragStart: () -> Void
    var onDragEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ScreenSharingTrackpadOverlay
        private var lastPan: CGPoint = .zero
        private var lastScroll: CGPoint = .zero
        private var lastHover: CGPoint?
        private var isDragging = false

        init(_ parent: ScreenSharingTrackpadOverlay) {
            self.parent = parent
        }

        func install(on view: UIView) {
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.numberOfTouchesRequired = 1

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            tap.numberOfTapsRequired = 1
            tap.numberOfTouchesRequired = 1
            tap.require(toFail: doubleTap)

            let twoTap = UITapGestureRecognizer(target: self, action: #selector(handleRightTap))
            twoTap.numberOfTouchesRequired = 2

            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.minimumNumberOfTouches = 1
            pan.maximumNumberOfTouches = 1

            let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
            scroll.minimumNumberOfTouches = 2
            scroll.maximumNumberOfTouches = 2

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.45

            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))

            [tap, doubleTap, twoTap, pan, scroll, longPress, hover].forEach {
                $0.delegate = self
                view.addGestureRecognizer($0)
            }
        }

        @objc private func handleTap() { parent.onLeftClick() }
        @objc private func handleDoubleTap() { parent.onDoubleClick() }
        @objc private func handleRightTap() { parent.onRightClick() }

        @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .began:
                lastPan = .zero
            case .changed:
                let t = gr.translation(in: view)
                let dx = Double(t.x - lastPan.x) * parent.sensitivity * 1.8
                let dy = Double(t.y - lastPan.y) * parent.sensitivity * 1.8
                lastPan = t
                if dx != 0 || dy != 0 {
                    parent.onMoveDelta(dx, dy)
                }
            default:
                lastPan = .zero
            }
        }

        @objc private func handleScroll(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .began:
                lastScroll = .zero
            case .changed:
                let t = gr.translation(in: view)
                let dx = Double(-(t.x - lastScroll.x))
                let dy = Double(t.y - lastScroll.y)
                lastScroll = t
                if dx != 0 || dy != 0 {
                    parent.onScroll(dx, dy)
                }
            default:
                lastScroll = .zero
            }
        }

        @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .began:
                isDragging = true
                lastPan = gr.location(in: view)
                parent.onDragStart()
            case .changed:
                guard isDragging else { return }
                let loc = gr.location(in: view)
                let dx = Double(loc.x - lastPan.x) * parent.sensitivity * 1.8
                let dy = Double(loc.y - lastPan.y) * parent.sensitivity * 1.8
                lastPan = loc
                if dx != 0 || dy != 0 {
                    parent.onMoveDelta(dx, dy)
                }
            case .ended, .cancelled, .failed:
                if isDragging {
                    isDragging = false
                    parent.onDragEnd()
                }
            default:
                break
            }
        }

        @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .began:
                lastHover = gr.location(in: view)
            case .changed:
                let loc = gr.location(in: view)
                if let prev = lastHover {
                    let dx = Double(loc.x - prev.x) * parent.sensitivity * 1.5
                    let dy = Double(loc.y - prev.y) * parent.sensitivity * 1.5
                    if dx != 0 || dy != 0 { parent.onMoveDelta(dx, dy) }
                }
                lastHover = loc
            default:
                lastHover = nil
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}

/// Sheet for entering or editing macOS Screen Sharing credentials (Mac account or VNC password).
struct ScreenSharingCredentialsSheet: View {
    let host: SavedScreenSharingHost
    let initialPassword: String
    let onConnect: (SavedScreenSharingHost, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var displayName: String
    @State private var authMode: RFBAuthMode
    @State private var username: String
    @State private var password: String
    @State private var remembersPassword: Bool
    @State private var viewOnly: Bool
    @FocusState private var focusedField: Field?

    private enum Field { case username, password }

    init(
        host: SavedScreenSharingHost,
        initialPassword: String = "",
        onConnect: @escaping (SavedScreenSharingHost, String) -> Void
    ) {
        self.host = host
        self.initialPassword = initialPassword
        self.onConnect = onConnect
        _displayName = State(initialValue: host.displayName)
        _authMode = State(initialValue: host.authMode)
        _username = State(initialValue: host.username)
        _password = State(initialValue: initialPassword)
        _remembersPassword = State(initialValue: host.remembersPassword)
        _viewOnly = State(initialValue: host.viewOnly)
    }

    private var canSubmit: Bool {
        switch authMode {
        case .macAccount:
            return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
        case .vncPassword:
            return !password.isEmpty
        case .none:
            return true
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ControlDesign.section) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(host.displayName)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(ControlDesign.ink)
                        ControlMono(text: "\(host.hostname):\(host.port) · macOS Screen Sharing", size: 9.5)
                    }

                    VStack(alignment: .leading, spacing: ControlDesign.stack) {
                        ControlMono(text: "Sign-in method")
                        Picker("Authentication", selection: $authMode) {
                            Text("Mac Account").tag(RFBAuthMode.macAccount)
                            Text("VNC Password").tag(RFBAuthMode.vncPassword)
                            Text("None").tag(RFBAuthMode.none)
                        }
                        .pickerStyle(.segmented)

                        if authMode == .macAccount {
                            TextField("Mac username (e.g. alex)", text: $username)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textContentType(.username)
                                .focused($focusedField, equals: .username)
                                .submitLabel(.next)
                                .onSubmit { focusedField = .password }
                                .padding(.horizontal, ControlDesign.inset)
                                .frame(minHeight: ControlDesign.lineHeight)
                                .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                        }

                        if authMode != .none {
                            SecureField(
                                authMode == .macAccount ? "Mac account password" : "VNC password",
                                text: $password
                            )
                            .textContentType(.password)
                            .focused($focusedField, equals: .password)
                            .submitLabel(.go)
                            .onSubmit(submit)
                            .padding(.horizontal, ControlDesign.inset)
                            .frame(minHeight: ControlDesign.lineHeight)
                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)

                            Toggle("Save password in Keychain", isOn: $remembersPassword)
                                .toggleStyle(ControlSwitchStyle())
                        }

                        ControlRule()
                        Toggle("View only", isOn: $viewOnly)
                            .toggleStyle(ControlSwitchStyle())

                        Text("Credentials stay on this device in Apple Keychain and are sent directly to your Mac over your private network.")
                            .font(.footnote)
                            .foregroundStyle(ControlDesign.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(ControlDesign.inset)
                    .controlGlass()
                }
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, ControlDesign.gap)
                .padding(.bottom, ControlDesign.section)
            }
            .background { ControlBackground() }
            .safeAreaInset(edge: .bottom) {
                ControlPrimaryButton(
                    title: "Connect",
                    symbol: "arrow.right",
                    fillsWidth: false,
                    action: submit
                )
                .disabled(!canSubmit)
                .opacity(canSubmit ? 1 : 0.45)
                .padding(.vertical, ControlDesign.stack)
                .frame(maxWidth: .infinity)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .tint(ControlDesign.accent)
        .onAppear {
            focusedField = (authMode == .macAccount && username.isEmpty) ? .username : .password
        }
    }

    private func submit() {
        guard canSubmit else { return }
        var updated = host
        updated.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? host.displayName
            : displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.authMode = authMode
        updated.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.remembersPassword = remembersPassword
        updated.viewOnly = viewOnly
        onConnect(updated, password)
    }
}
#endif
