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
    /// Around the picture, where it doesn't fill the view.
    var letterbox: UIColor = .black

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> VideoDisplayUIView {
        let view = VideoDisplayUIView()
        view.backgroundColor = letterbox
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
        uiView.backgroundColor = letterbox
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
        private let renderQueue = DispatchQueue(label: "com.vamp.rfb.pixelBufferRender", qos: .userInteractive)
        private let stateLock = NSLock()
        private var isRendering = false
        private var queuedImage: CGImage?

        func render(_ image: CGImage, into view: VideoDisplayUIView) {
            // Avoid re-blitting the exact same CGImage on unrelated SwiftUI updates.
            if lastRenderedImage === image { return }
            lastRenderedImage = image
            stateLock.lock()
            if isRendering {
                queuedImage = image
                stateLock.unlock()
                return
            }
            isRendering = true
            stateLock.unlock()
            dispatchRender(image, into: view)
        }

        private func dispatchRender(_ image: CGImage, into view: VideoDisplayUIView) {
            renderQueue.async { [weak self, weak view] in
                guard let self else { return }
                let buffer = self.makePixelBuffer(from: image)
                DispatchQueue.main.async {
                    if let buffer, let view {
                        view.display(pixelBuffer: buffer)
                    }
                    self.stateLock.lock()
                    let next = self.queuedImage
                    self.queuedImage = nil
                    if next == nil {
                        self.isRendering = false
                    }
                    self.stateLock.unlock()
                    if let next, let view {
                        self.dispatchRender(next, into: view)
                    }
                }
            }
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
    @Environment(\.isPaper) private var isPaper
    let host: SavedScreenSharingHost
    let connectHostname: String
    let connectPort: UInt16
    let initialCredentials: RFBCredentials
    @ObservedObject var appLock: AppLockService
    let switchableMacs: [ControlMacSwitchOption]
    let onSwitchMac: ((String) -> Void)?
    let onUpdateCredentials: (SavedScreenSharingHost, String) -> Void
    let onConnected: (UUID) -> Void
    var onConnectionStateChanged: ((Bool) -> Void)? = nil
    let onThumbnail: (CGImage) -> Void
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @AppStorage("client.clipboard.enabled") private var clipboardEnabled = true
    @AppStorage("client.screensharing.inputMode") private var storedInputMode = InputMode.direct.rawValue
    @AppStorage("client.screensharing.qualityMode") private var storedQualityMode = RFBQualityMode.balanced.rawValue
    @AppStorage("control.duo.deckLearned") private var deckLearned = false
    @AppStorage("client.security.appLockEnabled") private var appLockEnabled = false
    @AppStorage(PictureInPicturePreferences.autoStartKey) private var autoStartPiP = true
    @AppStorage(ControlGuidanceKeys.screenSharingTipSeen) private var screenSharingTipSeen = false
    @AppStorage(ControlTrackpadSpeed.storageKey) private var trackpadSpeed = ControlTrackpadSpeed.normal

    @StateObject private var session = RFBClientSession()
    @StateObject private var bluetoothInput = BluetoothInputController()
    @StateObject private var dictation = VoiceDictationService()
    @StateObject private var pictureInPicture = RemotePictureInPictureController()
    @State private var isPiPPaused = false
    @State private var showsControlsHelp = false
    @State private var showsFullGuide = false
    @State private var guideInitialTopic: ControlGuideTopic = .controls

    @State private var activeCredentials: RFBCredentials
    @State private var currentHost: SavedScreenSharingHost
    @State private var effectiveHostname: String
    @State private var effectivePort: UInt16
    @State private var bluetoothSink: ScreenSharingBluetoothSink?
    @State private var sshTunnelForwarder: SSHTunnelForwarder?
    @State private var sshTunnelStatus: String?
    @State private var sshTunnelError: String?
    @State private var sshHostKeyMismatch: (expected: String, actual: String, host: String, port: UInt16)?
    @State private var showsTrustHostKeyConfirm = false
    @State private var hasAttemptedConnection = false
    @State private var activeDeckMode: ControlDeckSurfaceMode? = nil
    @State private var deckDragOffset: CGFloat = 0
    @State private var duoDeckMode: ControlDeckSurfaceMode = .trackpad
    @AppStorage("control.duo.deckMode.laptop") private var laptopDuoDeckModeRaw = "trackpad"
    @AppStorage("control.duo.deckMode.book") private var bookDuoDeckModeRaw = "trackpad"
    @State private var isSystemKeyboardVisible = false
    /// Written on the iPhone keyboard, not sent yet. In memory only.
    @State private var composerDraft = ""
    @State private var showsShortcuts = false
    @State private var showsScreenAITools = false
    @State private var adjustsViewport = false
    @State private var controlsHidden = false
    @State private var fillScreen = false
    @State private var showsStats = false
    @State private var showsBluetoothStatus = false
    @State private var showsCredentialsEditor = false
    @State private var showsBiometricUnlockSetup = false
    @State private var biometricUnlockPasswordDraft = ""
    @State private var isBiometricUnlocking = false
    @State private var isSimulatorTouchMode = false
    @State private var isFullScreenTrackpadOnly = false
    @State private var viewportZoom: CGFloat = 1
    @State private var viewportOffset: CGSize = .zero
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var fold: ControlFold?
    @State private var windowSafeAreaInsets = EdgeInsets()
    @State private var lastHoverPoint: CGPoint?
    @State private var didMarkConnected = false
    @State private var isDetaching = false
    @State private var lastThumbnailFrameID: ObjectIdentifier?
    @StateObject private var annotationStore = AnnotationOverlayStore()
    @State private var shareScreenshotImage: UIImage?
    @State private var showsShareSheet = false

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
        appLock: AppLockService,
        switchableMacs: [ControlMacSwitchOption] = [],
        onSwitchMac: ((String) -> Void)? = nil,
        onUpdateCredentials: @escaping (SavedScreenSharingHost, String) -> Void,
        onConnected: @escaping (UUID) -> Void,
        onConnectionStateChanged: ((Bool) -> Void)? = nil,
        onThumbnail: @escaping (CGImage) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.host = host
        self.connectHostname = connectHostname
        self.connectPort = connectPort
        self.initialCredentials = credentials
        self._appLock = ObservedObject(wrappedValue: appLock)
        self.switchableMacs = switchableMacs
        self.onSwitchMac = onSwitchMac
        self.onUpdateCredentials = onUpdateCredentials
        self.onConnected = onConnected
        self.onConnectionStateChanged = onConnectionStateChanged
        self.onThumbnail = onThumbnail
        self.onClose = onClose
        _activeCredentials = State(initialValue: credentials)
        _currentHost = State(initialValue: host)
        _effectiveHostname = State(initialValue: connectHostname)
        _effectivePort = State(initialValue: connectPort)
    }

    private var isConnected: Bool {
        if case .connected = session.state { return true }
        return false
    }

    /// Stable key for `ActiveTransportRegistry` so the age-gate / usage-cap
    /// disconnectAll path reaches this RFB session, not just Vamp Sync.
    private var transportRegistrationID: String {
        "rfb-ios-\(ObjectIdentifier(session).hashValue)"
    }

    private func registerActiveTransport() {
        let id = transportRegistrationID
        let rfbSession = session
        ActiveTransportRegistry.shared.register(
            id: id,
            kind: .screenSharingRFB,
            snapshotProvider: { [weak rfbSession] in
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
                    hostName: rfbSession.desktopName.isEmpty ? nil : rfbSession.desktopName,
                    isStreamingVideo: rfbSession.latestFrame != nil,
                    isConnectingOrReconnecting: !isConnected,
                    isViewOnly: rfbSession.isViewOnly,
                    startedAt: nil
                )
            },
            disconnectHandler: { [weak rfbSession] _ in
                rfbSession?.disconnect()
            }
        )
    }

    private var routeLabel: String {
        if currentHost.usesSSHTunnel { return "ssh tunnel" }
        if currentHost.isTailscale { return "tailscale" }
        if currentHost.isLoopbackTunnel { return "tunnel" }
        return "local"
    }

    private var activeEndpointDisplay: String {
        if let tunnel = currentHost.sshTunnel, tunnel.enabled {
            return "\(tunnel.sshHost):\(tunnel.sshPort) → \(tunnel.remoteTargetHost):\(tunnel.remoteTargetPort)"
        }
        return "\(effectiveHostname):\(effectivePort)"
    }

    var body: some View {
        GeometryReader { proxy in
            #if SCREENSHOTS
            let safeInsets: EdgeInsets = UserDefaults.standard.bool(forKey: "VampScreenshotStandardSafeInsets")
                ? EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0)
                : EdgeInsets(
                    top: max(proxy.safeAreaInsets.top, windowSafeAreaInsets.top),
                    leading: max(proxy.safeAreaInsets.leading, windowSafeAreaInsets.leading),
                    bottom: max(proxy.safeAreaInsets.bottom, windowSafeAreaInsets.bottom),
                    trailing: max(proxy.safeAreaInsets.trailing, windowSafeAreaInsets.trailing)
                )
            #else
            let safeInsets = EdgeInsets(
                top: max(proxy.safeAreaInsets.top, windowSafeAreaInsets.top),
                leading: max(proxy.safeAreaInsets.leading, windowSafeAreaInsets.leading),
                bottom: max(proxy.safeAreaInsets.bottom, windowSafeAreaInsets.bottom),
                trailing: max(proxy.safeAreaInsets.trailing, windowSafeAreaInsets.trailing)
            )
            #endif
            #if SCREENSHOTS
            let resolvedFold: ControlFold? = {
                if let simPose = UserDefaults.standard.string(forKey: "VampScreenshotSimulateDuoPose"), !simPose.isEmpty {
                    let isVertical = (simPose == "book")
                    let mid = ((isVertical ? proxy.size.width : proxy.size.height) / 2).rounded()
                    let band: CGRect = isVertical
                        ? CGRect(x: mid - 20, y: 0, width: 40, height: proxy.size.height)
                        : CGRect(x: 0, y: mid - 20, width: proxy.size.width, height: 40)
                    return ControlFold(isVertical: isVertical, crease: mid, divisionFrame: band, isHalfOpen: true)
                }
                return ControlFold.resolved(hingeFold: fold, in: proxy)
            }()
            #else
            let resolvedFold = ControlFold.resolved(hingeFold: fold, in: proxy)
            #endif
            ZStack {
                ControlSessionGround()

                if let resolvedFold, resolvedFold.isHalfOpen, isConnected {
                    duoDeckContent(viewSize: proxy.size, safeAreaInsets: safeInsets, fold: resolvedFold)
                } else {
                    standardContent(viewSize: proxy.size, safeAreaInsets: safeInsets, fold: resolvedFold)
                }

                if isFullScreenTrackpadOnly && isConnected && !session.isViewOnly {
                    ControlFullScreenTrackpadOverlay(
                        macName: currentHost.displayName,
                        sensitivity: bluetoothInput.mouseSensitivity,
                        appliesFullAcceleration: true,
                        onMoveDelta: { dx, dy in
                            let scale = rfbTrackpadDisplayScale
                            session.sendPointerDelta(dx: dx * scale, dy: dy * scale)
                        },
                        onLeftClick: { session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left) },
                        onDoubleClick: {
                            session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
                            session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
                        },
                        onRightClick: { session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.right) },
                        onMiddleClick: { session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.middle) },
                        onScroll: { dx, dy in session.sendScroll(deltaX: dx * 0.35, deltaY: dy * 0.35) },
                        onDragStart: { session.setPointerButton(RFBMouseButtonMask.left, down: true) },
                        onDragEnd: { session.setPointerButton(RFBMouseButtonMask.left, down: false) },
                        onThreeFingerSwipe: { direction in
                            AppHaptics.selection()
                            switch direction {
                            case .up:
                                session.sendKeyCombo(keySym: RFBKeySymMapper.upArrow, modifiers: [RFBKeySymMapper.controlLeft])
                            case .down:
                                session.sendKeyCombo(keySym: RFBKeySymMapper.downArrow, modifiers: [RFBKeySymMapper.controlLeft])
                            case .left:
                                session.sendKeyCombo(keySym: RFBKeySymMapper.rightArrow, modifiers: [RFBKeySymMapper.controlLeft])
                            case .right:
                                session.sendKeyCombo(keySym: RFBKeySymMapper.leftArrow, modifiers: [RFBKeySymMapper.controlLeft])
                            default:
                                break
                            }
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
            .background { ControlHingeReader(fold: $fold) }
            .background { ControlSafeAreaInsetsReader(insets: $windowSafeAreaInsets) }
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: resolvedFold?.isHalfOpen)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: resolvedFold?.isVertical)
            .onChange(of: resolvedFold?.isHalfOpen) { wasHalfOpen, halfOpen in
                if halfOpen == true {
                    deckLearned = true
                    // Restore the deck the user last chose for this hinge pose (book vs laptop).
                    let raw = resolvedFold?.isVertical == true ? bookDuoDeckModeRaw : laptopDuoDeckModeRaw
                    duoDeckMode = ControlDeckSurfaceMode(storageValue: raw)
                } else if wasHalfOpen == true && resolvedFold == nil {
                    // Folded shut onto the Duo cover screen: dismiss floating deck and reset zoom
                    // so the live Mac desktop stays unobstructed on the cover display.
                    activeDeckMode = nil
                    deckDragOffset = 0
                    showsShortcuts = false
                    viewportZoom = 1.0
                    viewportOffset = .zero
                }
            }
            .onChange(of: duoDeckMode) { _, mode in
                if resolvedFold?.isVertical == true {
                    bookDuoDeckModeRaw = mode.storageValue
                } else {
                    laptopDuoDeckModeRaw = mode.storageValue
                }
            }
        }
        .ignoresSafeArea(.container)
        .defersSystemGestures(on: .bottom)
        .statusBarHidden(controlsHidden)
        .onAppear { registerActiveTransport() }
        .onDisappear { ActiveTransportRegistry.shared.unregister(id: transportRegistrationID) }
        .task {
            #if SCREENSHOTS
            if UserDefaults.standard.bool(forKey: "VampScreenshotShowsShortcuts") {
                showsShortcuts = true
            }
            if UserDefaults.standard.bool(forKey: "VampScreenshotAdjustsViewport") {
                adjustsViewport = true
            }
            let sampleZoom = UserDefaults.standard.double(forKey: "VampScreenshotViewportZoom")
            if sampleZoom > 1.0 {
                viewportZoom = CGFloat(sampleZoom)
            }
            if UserDefaults.standard.bool(forKey: "VampScreenshotFillScreen") {
                fillScreen = true
            }
            if UserDefaults.standard.bool(forKey: "VampScreenshotShowsStats") {
                showsStats = true
            }
            if let sampleToast = UserDefaults.standard.string(forKey: "VampScreenshotToast"), !sampleToast.isEmpty {
                toastMessage = sampleToast
            }
            if let sampleDeck = UserDefaults.standard.string(forKey: "VampScreenshotDeckMode"), !sampleDeck.isEmpty {
                switch sampleDeck {
                case "keyboard":
                    activeDeckMode = .keyboard
                    duoDeckMode = .keyboard
                case "trackpad":
                    activeDeckMode = .trackpad
                    duoDeckMode = .trackpad
                case "systemKeyboard":
                    activeDeckMode = .systemKeyboard
                    duoDeckMode = .systemKeyboard
                default:
                    break
                }
            }
            #endif
            if let restoredQuality = RFBQualityMode(rawValue: storedQualityMode) {
                session.qualityMode = restoredQuality
            }
            let sink = ScreenSharingBluetoothSink(session: session)
            bluetoothSink = sink
            bluetoothInput.sink = sink
            bluetoothInput.startObserving()

            session.onRemoteClipboard = { [self] text in
                guard clipboardEnabled else { return }
                UIPasteboard.general.string = text
                showToast(String(localized: "Copied from Mac"))
            }
            session.onBell = {
                AppHaptics.impact(.light)
            }
            dictation.onText = { [weak weakSession = session, self] text in
                guard let session = weakSession, !session.isViewOnly else { return }
                session.sendText(text)
                showToast(String(localized: "Typed dictated text"))
            }
            pictureInPicture.onPauseStateChanged = { paused in
                isPiPPaused = paused
                if !paused && isConnected {
                    session.requestFullRefresh()
                }
            }
            pictureInPicture.onDidStop = { [self] in
                guard !isDetaching else { return }
                if UIApplication.shared.applicationState == .background {
                    isDetaching = true
                    session.disconnect()
                    onClose()
                }
            }

            await startConnection()
        }
        .task(id: isConnected) {
            guard isConnected else { return }
            while !Task.isCancelled && isConnected {
                if scenePhase == .active, let frame = session.latestFrame {
                    let frameID = ObjectIdentifier(frame)
                    if frameID != lastThumbnailFrameID {
                        lastThumbnailFrameID = frameID
                        onThumbnail(frame)
                    }
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onChange(of: session.state) { _, newState in
            let connectedNow: Bool
            if case .connected = newState {
                connectedNow = true
                if !didMarkConnected {
                    didMarkConnected = true
                    onConnected(currentHost.id)
                    AppHaptics.selection()
                }
            } else {
                connectedNow = false
            }
            onConnectionStateChanged?(connectedNow)
            syncPiPEligibility()
        }
        .onChange(of: session.qualityMode) { _, mode in
            storedQualityMode = mode.rawValue
        }
        .onChange(of: session.latestFrame != nil) { _, _ in
            syncPiPEligibility()
            pictureInPicture.notifyPlaybackStateChanged()
        }
        .onChange(of: autoStartPiP) { _, _ in
            syncPiPEligibility()
        }
        .onChange(of: appLockEnabled) { _, enabled in
            if enabled && pictureInPicture.isActive { pictureInPicture.stop() }
            syncPiPEligibility()
        }
        .onChange(of: appLock.isLocked) { _, locked in
            if locked && pictureInPicture.isActive { pictureInPicture.stop() }
            syncPiPEligibility()
        }
        .onChange(of: dictation.errorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            showToast(message)
        }
        .onChange(of: pictureInPicture.lastErrorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            showToast(message)
            pictureInPicture.lastErrorMessage = nil
        }
        .onChange(of: activeDeckMode == .systemKeyboard || duoDeckMode == .systemKeyboard || pictureInPicture.isActive || showsControlsHelp || showsFullGuide || showsBluetoothStatus || showsCredentialsEditor || showsBiometricUnlockSetup) { _, paused in
            bluetoothInput.sink = paused ? nil : bluetoothSink
        }
        .onChange(of: session.isViewOnly) { _, viewOnly in
            if viewOnly {
                if dictation.isRecording { dictation.cancel() }
                activeDeckMode = nil
                isFullScreenTrackpadOnly = false
                isSimulatorTouchMode = false
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && isConnected {
                session.requestFullRefresh()
            }
        }
        .onDisappear {
            isDetaching = true
            onConnectionStateChanged?(false)
            pictureInPicture.detach()
            toastTask?.cancel()
            if dictation.isRecording { dictation.cancel() }
            bluetoothInput.stopObserving()
            if let frame = session.latestFrame, ObjectIdentifier(frame) != lastThumbnailFrameID {
                lastThumbnailFrameID = ObjectIdentifier(frame)
                onThumbnail(frame)
            }
            session.disconnect()
            sshTunnelForwarder?.stop()
            sshTunnelForwarder = nil
        }
        .sheet(isPresented: $showsShareSheet) {
            if let img = shareScreenshotImage {
                ControlShareSheet(items: [img])
            }
        }
        .sheet(isPresented: $showsScreenAITools) {
            ScreenAIToolsView(
                frameSource: { session.latestFrame.map { .image($0) } },
                onSendText: { text in
                    guard !session.isViewOnly else { return }
                    session.sendText(text)
                },
                onSendKey: { keyCode in
                    guard !session.isViewOnly else { return }
                    session.sendMacKeyTap(keyCode: keyCode)
                },
                allowsRemoteInput: !session.isViewOnly
            )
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
                        guideInitialTopic = .controls
                        showsFullGuide = true
                    }
                }
            )
        }
        .sheet(isPresented: $showsFullGuide) {
            ControlGuideView(initialTopic: guideInitialTopic)
                .preferredColorScheme(isPaper ? .light : .dark)
                .controlPresentationSizing(.page)
        }
        .sheet(isPresented: $showsCredentialsEditor) {
            ScreenSharingCredentialsSheet(
                host: currentHost,
                initialPassword: activeCredentials.password,
                allowsEditingEndpoint: true
            ) { updatedHost, newPassword in
                let endpointChanged = updatedHost.hostname != currentHost.hostname || updatedHost.port != currentHost.port
                currentHost = updatedHost
                if endpointChanged {
                    effectiveHostname = updatedHost.hostname
                    effectivePort = updatedHost.port
                }
                activeCredentials = RFBCredentials(
                    authMode: updatedHost.authMode,
                    username: updatedHost.username,
                    password: newPassword
                )
                onUpdateCredentials(updatedHost, newPassword)
                showsCredentialsEditor = false
                Task { await startConnection() }
            }
            .controlPresentationSizing(.form)
        }
        .sheet(isPresented: $showsBiometricUnlockSetup) {
            NavigationStack {
                let biometry = MacUnlockCredentialStore.currentBiometry
                ScrollView {
                    VStack(spacing: ControlDesign.section) {
                        Image(systemName: biometry.symbolName)
                            .font(.system(size: 40, weight: .ultraLight))
                            .foregroundStyle(ControlDesign.primary)
                            .padding(.top, ControlDesign.gap)

                        VStack(spacing: ControlDesign.gap) {
                            Text("Unlock \(currentHost.displayName)")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(ControlDesign.ink)
                            Text("Save your Mac login password in Apple Keychain on this device so you can unlock the Lock Screen with \(biometry.displayName).")
                                .font(.subheadline)
                                .foregroundStyle(ControlDesign.secondary)
                                .multilineTextAlignment(.center)
                        }

                        SecureField("Mac login password", text: $biometricUnlockPasswordDraft)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .privacySensitive()
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                            .onSubmit { saveAndSubmitRFBBiometricPassword() }

                        ControlPrimaryButton(
                            title: "Save & Unlock with \(biometry.displayName)",
                            symbol: biometry.symbolName,
                            isDisabled: biometricUnlockPasswordDraft.isEmpty,
                            fillsWidth: true
                        ) {
                            saveAndSubmitRFBBiometricPassword()
                        }

                        if MacUnlockCredentialStore.hasSavedPassword(for: rfbUnlockHostKey) {
                            Button(role: .destructive) {
                                MacUnlockCredentialStore.deletePassword(for: rfbUnlockHostKey)
                                biometricUnlockPasswordDraft = ""
                                showsBiometricUnlockSetup = false
                                showToast(String(localized: "Removed saved unlock password"))
                            } label: {
                                Text("Forget Saved Password")
                                    .font(.footnote.weight(.semibold))
                            }
                            .frame(minHeight: ControlDesign.minTouchTarget)
                        }

                        Text("Passwords stay strictly in Apple Keychain on this device and never sync over iCloud.")
                            .font(.caption)
                            .foregroundStyle(ControlDesign.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(ControlDesign.gutter)
                    .frame(maxWidth: ControlDesign.readableWidth)
                    .frame(maxWidth: .infinity)
                }
                .background { ControlBackground() }
                .navigationTitle("\(biometry.displayName) Unlock")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            biometricUnlockPasswordDraft = ""
                            showsBiometricUnlockSetup = false
                        }
                    }
                }
            }
            .fontDesign(.default)
            .tint(ControlDesign.primary)
            .presentationDetents([.medium])
        }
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
        .alert("Trust New SSH Host Key?", isPresented: $showsTrustHostKeyConfirm) {
            Button("Trust & Reconnect", role: .destructive) {
                if let mismatch = sshHostKeyMismatch {
                    SSHTunnelKeyStore.clearPinnedFingerprint(host: mismatch.host, port: mismatch.port)
                    sshHostKeyMismatch = nil
                    Task { await startConnection() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let mismatch = sshHostKeyMismatch {
                Text("Only continue if you reinstalled macOS or reassigned this Mac’s IP.\n\nPrevious: \(mismatch.expected)\nNew: \(mismatch.actual)")
            }
        }
    }

    // MARK: - Standard Fullscreen Layout

    /// The iPhone keyboard shrinks the view by about 300 pt, which alone must not read as landscape.
    private func heightWithoutKeyboard(_ viewSize: CGSize) -> CGFloat {
        viewSize.height + (isSystemKeyboardVisible ? 300 : 0)
    }

    private func isCompactHeight(_ viewSize: CGSize) -> Bool {
        heightWithoutKeyboard(viewSize) < 520
    }

    private func portraitDeckGeometry(
        viewSize: CGSize,
        safeAreaInsets: EdgeInsets
    ) -> (trackpadWellHeight: CGFloat?, desktopOffsetY: CGFloat, desktopScale: CGFloat) {
        let isPortrait = heightWithoutKeyboard(viewSize) >= viewSize.width
        guard isConnected,
              let mode = activeDeckMode,
              !session.isViewOnly,
              !pictureInPicture.isActive
        else {
            return (nil, 0, 1.0)
        }
        guard isPortrait else {
            // Wide screens: the picture gives up just the composer bar's height (54).
            guard mode == .systemKeyboard, !fillScreen else { return (nil, 0, 1.0) }
            let barHeight = 54 + (isSystemKeyboardVisible ? 0 : safeAreaInsets.bottom)
            return (nil, -barHeight / 2, max(viewSize.height - barHeight, 1) / max(viewSize.height, 1))
        }

        let aspect: CGFloat = {
            if session.desktopSize.width > 0 && session.desktopSize.height > 0 {
                return min(max(session.desktopSize.height / session.desktopSize.width, 0.35), 2.5)
            }
            return 10.0 / 16.0
        }()
        let fittedH = min(viewSize.height, viewSize.width * aspect)
        let bottomPad: CGFloat = (mode == .systemKeyboard && isSystemKeyboardVisible)
            ? 4
            : max(safeAreaInsets.bottom, 8)
        let topClearance = max(safeAreaInsets.top, 16) + 52

        let availableBelowDesktop = viewSize.height - bottomPad - (topClearance + fittedH + 14)
        let adaptiveTrackpadWell = min(max(210, availableBelowDesktop - 86), 320)
        if fillScreen {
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
        // If the Mac display (e.g. tall / portrait Mac) is taller than the open band above the deck,
        // gently scale it to fit between topClearance and deckTopY so the macOS Menu Bar never collides
        // with the status bar / Dynamic Island and windows never hide behind the keyboard or trackpad.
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
    private func standardContent(viewSize: CGSize, safeAreaInsets: EdgeInsets, fold: ControlFold?) -> some View {
        let isFlatBook = fold?.isVertical == true && fold?.isHalfOpen != true
        let deckMetrics = portraitDeckGeometry(viewSize: viewSize, safeAreaInsets: safeAreaInsets)
        let isDeckVisible = isConnected && activeDeckMode != nil && !session.isViewOnly && !pictureInPicture.isActive

        // Single permanently mounted ZStack: desktopSurface NEVER changes structural identity when
        // opening, switching, dragging, or dismissing the input deck — zero video layer flutter.
        ZStack {
            if isConnected {
                desktopSurface(in: viewSize)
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
            } else {
                connectionOverlay(safeAreaInsets: safeAreaInsets)
            }
        }
        .overlay(alignment: .top) {
            topOverlays(safeAreaInsets: safeAreaInsets, showsDeckWayfinding: isDeckVisible && !controlsHidden)
        }
        .overlay(alignment: .bottom) {
            if isConnected {
                bottomOverlay(
                    viewSize: viewSize,
                    safeAreaInsets: safeAreaInsets,
                    pinToTrailingHalf: isFlatBook,
                    fold: fold,
                    preferredTrackpadHeight: deckMetrics.trackpadWellHeight
                )
            }
        }
        .animation(
            reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.90),
            value: isDeckVisible
        )
    }

    // MARK: - iPhone Duo Half-Folded Deck (Laptop & Book Poses)

    private func duoDeckContent(viewSize: CGSize, safeAreaInsets: EdgeInsets, fold: ControlFold) -> some View {
        let isVertical = fold.isVertical
        let primarySpan = max(fold.primaryEnd, 160)
        let secondaryStart = fold.secondaryStart
        let secondarySpan = max((isVertical ? viewSize.width : viewSize.height) - secondaryStart, 180)
        let layout = isVertical
            ? AnyLayout(HStackLayout(spacing: 0))
            : AnyLayout(VStackLayout(spacing: 0))

        return layout {
            // Primary half (top when turned to laptop pose, leading in book pose):
            // clean, unobstructed Mac desktop + top status pills.
            let screenSize = isVertical
                ? CGSize(width: primarySpan, height: viewSize.height)
                : CGSize(width: viewSize.width, height: primarySpan)
            desktopSurface(in: screenSize)
                .frame(width: screenSize.width, height: screenSize.height)
                .clipped()
                .overlay(alignment: .top) {
                    topOverlays(safeAreaInsets: EdgeInsets(
                        top: safeAreaInsets.top,
                        leading: safeAreaInsets.leading,
                        bottom: 0,
                        trailing: isVertical ? 8 : safeAreaInsets.trailing
                    ))
                }

            Spacer()
                .frame(
                    width: isVertical ? fold.bandThickness : nil,
                    height: isVertical ? nil : fold.bandThickness
                )

            // Secondary half (lower half in laptop pose, trailing half in book pose):
            // defaults to a full laptop Trackpad, with 1-tap swap to the 5-row Mac keyboard.
            VStack(spacing: 8) {
                if adjustsViewport {
                    viewportAdjustmentPill
                }
                if session.isViewOnly {
                    VStack(spacing: 10) {
                        Image(systemName: "eye")
                            .font(.title2.weight(.light))
                            .foregroundStyle(ControlDesign.chrome.opacity(0.65))
                        Text("View Only mode")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ControlDesign.chrome)
                        Text("Tap VIEW ONLY above to enable the trackpad and Mac keyboard.")
                            .font(.caption)
                            .foregroundStyle(ControlDesign.chrome.opacity(0.68))
                            .multilineTextAlignment(.center)
                        controlDock(isDeckMode: true)
                            .padding(.top, 4)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ControlDesign.chrome.opacity(0.05), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                } else {
                    screenSharingInputDeck(
                        style: .duoPane,
                        mode: $duoDeckMode,
                        isCompactHeight: false
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.top, isVertical ? max(safeAreaInsets.top, 10) : 6)
            .padding(.leading, isVertical ? 8 : max(safeAreaInsets.leading, 10))
            .padding(.trailing, max(safeAreaInsets.trailing, 10))
            // The view already ends at the iPhone keyboard; its safe area would count it twice.
            .padding(.bottom, isSystemKeyboardVisible ? 6 : max(safeAreaInsets.bottom, 10))
            .frame(
                width: isVertical ? secondarySpan : viewSize.width,
                height: isVertical ? viewSize.height : secondarySpan
            )
            .background(isPaper ? Color.clear : Color(white: 0.06))
        }
    }

    private func syncPiPEligibility() {
        let lockBlocking = appLockEnabled || appLock.isEnabled || appLock.isLocked
        pictureInPicture.updateAutoStartEligibility(
            userPreferenceEnabled: autoStartPiP && isConnected,
            appLockEnabled: lockBlocking,
            hostLocked: !isConnected,
            hasDecodedFrame: session.latestFrame != nil && isConnected
        )
    }

    // MARK: - Live Desktop Surface & Gestures

    private func desktopSurface(in containerSize: CGSize) -> some View {
        let pictureRect = fittedPictureRect(in: containerSize)
        return ZStack {
            #if SCREENSHOTS
            if let frameImage = session.latestFrame {
                Image(decorative: frameImage, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: fillScreen ? .fill : .fit)
                    .scaleEffect(viewportZoom, anchor: .center)
                    .offset(viewportOffset)
                    .frame(width: containerSize.width, height: containerSize.height)
                    .clipped()
            } else {
                (isPaper ? Color.clear : .black)
                    .frame(width: containerSize.width, height: containerSize.height)
            }
            #else
            ScreenSharingCanvasView(
                frameImage: session.latestFrame,
                fillScreen: fillScreen,
                pictureInPicture: pictureInPicture,
                isPaused: isPiPPaused,
                letterbox: isPaper ? .clear : .black
            )
                .scaleEffect(viewportZoom, anchor: .center)
                .offset(viewportOffset)
                .frame(width: containerSize.width, height: containerSize.height)
            #endif

            if session.latestFrame != nil {
                ControlPictureOutline(rect: pictureRect)
                    .scaleEffect(viewportZoom, anchor: .center)
                    .offset(viewportOffset)
                    .frame(width: containerSize.width, height: containerSize.height)
            }

            if let cursorImage = session.cursorImage, !pictureInPicture.isActive {
                remoteCursorView(cursorImage: cursorImage, pictureRect: pictureRect, containerSize: containerSize)
                    .allowsHitTesting(false)
            }

            if pictureInPicture.isActive {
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
                        if isSimulatorTouchMode {
                            session.sendPointerNormalized(x: norm.x, y: norm.y, buttonMask: RFBMouseButtonMask.left)
                        } else {
                            session.sendPointerNormalized(x: norm.x, y: norm.y)
                        }
                    },
                    onPointerEnded: {
                        if isSimulatorTouchMode {
                            session.setPointerButton(RFBMouseButtonMask.left, down: false)
                        }
                    },
                    onScroll: { dx, dy in
                        session.sendScroll(deltaX: dx * 0.25, deltaY: dy * 0.25)
                    },
                    onViewportPan: { delta in
                        viewportOffset = clampedViewportOffset(
                            CGSize(width: viewportOffset.width + delta.width, height: viewportOffset.height + delta.height),
                            zoom: viewportZoom,
                            in: containerSize,
                            pictureRect: pictureRect
                        )
                    },
                    onPinchChanged: { scale, focalPoint in
                        let oldZoom = viewportZoom
                        let nextZoom = min(max(viewportZoom * scale, 1.0), 4.0)
                        viewportZoom = nextZoom
                        guard nextZoom > 1.0 else {
                            viewportOffset = .zero
                            return
                        }
                        let ratio = nextZoom / max(oldZoom, 0.001)
                        let center = CGPoint(x: containerSize.width / 2, y: containerSize.height / 2)
                        let anchored = CGSize(
                            width: viewportOffset.width + (1 - ratio) * (focalPoint.x - center.x - viewportOffset.width),
                            height: viewportOffset.height + (1 - ratio) * (focalPoint.y - center.y - viewportOffset.height)
                        )
                        viewportOffset = clampedViewportOffset(anchored, zoom: nextZoom, in: containerSize, pictureRect: pictureRect)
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
                    sensitivity: bluetoothInput.mouseSensitivity * trackpadSpeed.multiplier,
                    onMoveDelta: { dx, dy in
                        let scale = rfbTrackpadDisplayScale
                        session.sendPointerDelta(dx: dx * scale, dy: dy * scale)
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
                        session.sendScroll(deltaX: dx * 0.32, deltaY: dy * 0.32)
                    },
                    onDragStart: {
                        AppHaptics.impact(.medium)
                        session.setPointerButton(RFBMouseButtonMask.left, down: true)
                    },
                    onDragEnd: {
                        session.setPointerButton(RFBMouseButtonMask.left, down: false)
                    },
                    onThreeFingerSwipe: { direction in
                        AppHaptics.selection()
                        switch direction {
                        case .up:
                            session.sendKeyCombo(keySym: RFBKeySymMapper.upArrow, modifiers: [RFBKeySymMapper.controlLeft])
                        case .down:
                            session.sendKeyCombo(keySym: RFBKeySymMapper.downArrow, modifiers: [RFBKeySymMapper.controlLeft])
                        case .left:
                            session.sendKeyCombo(keySym: RFBKeySymMapper.rightArrow, modifiers: [RFBKeySymMapper.controlLeft])
                        case .right:
                            session.sendKeyCombo(keySym: RFBKeySymMapper.leftArrow, modifiers: [RFBKeySymMapper.controlLeft])
                        default:
                            break
                        }
                    }
                )
            }

            if session.latestFrame != nil, annotationStore.isVisible, !pictureInPicture.isActive {
                // Markup must sit ABOVE the gesture/trackpad layers: those views span the
                // whole surface and consume every touch, which made the canvas and its
                // Clear/Done buttons unreachable while it lived underneath them.
                AnnotationCanvasOverlay(store: annotationStore)
                    .scaleEffect(viewportZoom, anchor: .center)
                    .offset(viewportOffset)
                    .frame(width: containerSize.width, height: containerSize.height)
            }
        }
    }

    // MARK: - Top Overlays (Display Switcher, Stats, Zoom Badge, Dictation, Toast)

    private func topOverlays(safeAreaInsets: EdgeInsets, showsDeckWayfinding: Bool = false) -> some View {
        VStack(spacing: 8) {
            if showsDeckWayfinding {
                HStack(spacing: 8) {
                    Button {
                        AppHaptics.selection()
                        onClose()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.caption.weight(.bold))
                            Text("End")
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
                    .accessibilityLabel("End Screen Sharing session")

                    Spacer(minLength: 8)

                    // Mac switching lives in More › Switch Mac so nothing floats over
                    // the top of the Mac screen.

                    moreOptionsMenu(isDeckMode: false) {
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
            }

            if isConnected && (!controlsHidden || session.isViewOnly || viewportZoom > 1.01 || isSimulatorTouchMode) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if !controlsHidden && session.screens.count > 1 {
                            displaySwitcherBar
                        }
                        if isSimulatorTouchMode {
                            Button {
                                AppHaptics.selection()
                                isSimulatorTouchMode = false
                                showToast(String(localized: "Simulator Touch off"))
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "hand.draw.fill")
                                        .font(.caption2.weight(.semibold))
                                    Text("SIM TOUCH")
                                        .font(.caption2.weight(.bold).monospaced())
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 32)
                                .background(ControlDesign.primary.opacity(0.92), in: Capsule())
                                .controlHitTarget()
                            }
                            .buttonStyle(.plain)
                        }
                        if session.isViewOnly {
                            Button {
                                AppHaptics.selection()
                                session.isViewOnly = false
                                showToast(String(localized: "Control enabled"))
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "eye")
                                        .font(.caption2.weight(.bold))
                                    Text("VIEW ONLY")
                                        .font(.caption2.weight(.semibold).monospaced())
                                }
                                .foregroundStyle(ControlDesign.chrome.opacity(0.95))
                                .padding(.horizontal, 12)
                                .frame(minHeight: 34)
                                .background(ControlDesign.chromeGround(0.72), in: Capsule())
                                .overlay { Capsule().strokeBorder(ControlDesign.chrome.opacity(0.22), lineWidth: 0.7) }
                                .controlHitTarget()
                            }
                            .buttonStyle(ControlPressStyle())
                            .accessibilityLabel("View Only active")
                            .accessibilityHint("Double-tap to enable remote mouse and keyboard control")
                        }
                        if viewportZoom > 1.01 && !adjustsViewport {
                            Button {
                                AppHaptics.selection()
                                withAnimation(reduceMotion ? nil : .snappy) {
                                    viewportZoom = 1.0
                                    viewportOffset = .zero
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(verbatim: String(format: "%.1f×", viewportZoom))
                                        .font(.caption2.weight(.bold).monospaced())
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.bold))
                                }
                                .foregroundStyle(ControlDesign.chrome)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 34)
                                .background(ControlDesign.chromeGround(0.72), in: Capsule())
                                .overlay { Capsule().strokeBorder(ControlDesign.chrome.opacity(0.22), lineWidth: 0.7) }
                                .controlHitTarget()
                            }
                            .buttonStyle(ControlPressStyle())
                            .accessibilityLabel(Text("Reset zoom from \(String(format: "%.1f", viewportZoom))x"))
                        }
                        if !controlsHidden && showsStats {
                            statsPill
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }

            if dictation.isRecording {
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
                        showToast(String(localized: "Dictation cancelled"))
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

            if let toastMessage {
                Text(toastMessage)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ControlDesign.chrome)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(ControlDesign.chromeGround(0.82), in: Capsule())
                    .overlay { Capsule().strokeBorder(ControlDesign.chrome.opacity(0.16), lineWidth: 0.6) }
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .padding(.top, max(safeAreaInsets.top, 12) + 6)
        .padding(.leading, max(safeAreaInsets.leading, 14))
        .padding(.trailing, max(safeAreaInsets.trailing, 14))
        .environment(\.colorScheme, isPaper ? .light : .dark)
    }

    private var displaySwitcherBar: some View {
        HStack(spacing: 4) {
            displayChip(title: "All", isSelected: session.selectedScreenID == nil) {
                session.selectScreen(nil)
                viewportZoom = 1.0
                viewportOffset = .zero
            }
            ForEach(Array(session.screens.enumerated()), id: \.element.id) { index, screen in
                displayChip(title: "Display \(index + 1)", isSelected: session.selectedScreenID == screen.id) {
                    session.selectScreen(screen.id)
                    viewportZoom = 1.0
                    viewportOffset = .zero
                }
            }
        }
        .padding(4)
        .controlGlass(radius: 22, emphasis: .control)
    }

    private func displayChip(title: LocalizedStringKey, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold).monospaced())
                .foregroundStyle(isSelected ? ControlDesign.chromeInverse : ControlDesign.chrome)
                .padding(.horizontal, 11)
                .frame(minHeight: 32)
                .background(isSelected ? ControlDesign.chrome : Color.clear, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var statsPill: some View {
        let visibleSize = session.visibleDesktopRect.size
        let w = visibleSize.width > 0 ? Int(visibleSize.width) : session.stats.width
        let h = visibleSize.height > 0 ? Int(visibleSize.height) : session.stats.height
        let res = "\(w)×\(h)"
        let fps = String(format: "%.0f fps", session.stats.fps)
        let rate = session.stats.kbps >= 1000
            ? String(format: "%.1f Mbps", session.stats.kbps / 1000)
            : String(format: "%.0f kbps", session.stats.kbps)
        return Text("VNC · \(routeLabel.uppercased()) · \(res) · \(fps) · \(rate)")
            .font(.caption2.weight(.semibold).monospaced())
            .foregroundStyle(ControlDesign.chrome.opacity(0.92))
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .background(ControlDesign.chromeGround(0.72), in: Capsule())
            .overlay { Capsule().strokeBorder(ControlDesign.chrome.opacity(0.14), lineWidth: 0.6) }
    }

    // MARK: - Bottom Dock & Keyboard

    private var viewportAdjustmentPill: some View {
        HStack(spacing: 10) {
            Text(verbatim: String(format: "Zoom %.1f× · Clicks paused", viewportZoom))
                .font(.caption2.weight(.semibold).monospaced())
                .foregroundStyle(ControlDesign.chrome.opacity(0.92))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            if viewportZoom > 1.01 || viewportOffset != .zero {
                Button("Reset") {
                    AppHaptics.selection()
                    withAnimation(reduceMotion ? nil : .snappy) {
                        viewportZoom = 1.0
                        viewportOffset = .zero
                    }
                }
                .font(.caption2.weight(.bold).monospaced())
                .foregroundStyle(ControlDesign.chrome)
                .padding(.horizontal, 11)
                .frame(minHeight: 32)
                .background(ControlDesign.chrome.opacity(0.18), in: Capsule())
                .buttonStyle(ControlPressStyle())
            }
            Button("Done") {
                AppHaptics.selection()
                adjustsViewport = false
            }
            .font(.caption2.weight(.bold).monospaced())
            .foregroundStyle(ControlDesign.chromeInverse)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(ControlDesign.chrome, in: Capsule())
            .buttonStyle(ControlPressStyle())
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .controlGlass(radius: 24, emphasis: .elevated)
    }

    @ViewBuilder
    private func bottomOverlay(
        viewSize: CGSize,
        safeAreaInsets: EdgeInsets,
        pinToTrailingHalf: Bool = false,
        fold: ControlFold? = nil,
        preferredTrackpadHeight: CGFloat? = nil
    ) -> some View {
        let secondaryStart = fold?.secondaryStart
        VStack(spacing: 8) {
            if let deckBinding = activeDeckBinding, !session.isViewOnly {
                let deckMaxWidth: CGFloat = (pinToTrailingHalf && secondaryStart != nil)
                    ? min(560, max(viewSize.width - secondaryStart! - safeAreaInsets.trailing - 16, 300))
                    : 560
                let maxLandscapeHeight: CGFloat? = isCompactHeight(viewSize) ? viewSize.height * 0.64 : nil
                // The composer bar spans the whole keyboard; only its contents keep clear of the edges.
                let isBar = activeDeckMode == .systemKeyboard
                let isUpright = heightWithoutKeyboard(viewSize) >= viewSize.width
                let barInsets = EdgeInsets(
                    top: 0,
                    leading: isUpright ? 0 : safeAreaInsets.leading,
                    bottom: isSystemKeyboardVisible ? 0 : safeAreaInsets.bottom,
                    trailing: isUpright ? 0 : safeAreaInsets.trailing
                )
                screenSharingInputDeck(
                    style: .sheet,
                    mode: deckBinding,
                    isCompactHeight: isCompactHeight(viewSize),
                    composerBarInsets: barInsets,
                    maxSheetHeight: maxLandscapeHeight,
                    preferredTrackpadHeight: preferredTrackpadHeight
                )
                .frame(maxWidth: isBar ? .infinity : deckMaxWidth)
                .frame(maxWidth: .infinity, alignment: pinToTrailingHalf ? .trailing : .center)
                .padding(.leading, isBar ? 0 : (pinToTrailingHalf ? 8 : max(safeAreaInsets.leading, 8)))
                .padding(.trailing, isBar ? 0 : max(safeAreaInsets.trailing, 8))
                .padding(.bottom, isBar ? 0 : max(safeAreaInsets.bottom, 8))
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            } else if controlsHidden {
                HStack {
                    Spacer()
                    Button {
                        AppHaptics.selection()
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { controlsHidden = false }
                    } label: {
                        Image(systemName: "eye")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ControlDesign.chrome)
                            .frame(width: 44, height: 44)
                            .controlGlass(radius: 22, interactive: true, emphasis: .control)
                    }
                    .buttonStyle(ControlPressStyle())
                    .accessibilityLabel("Show session controls")
                }
                .padding(.leading, max(safeAreaInsets.leading, 16))
                .padding(.trailing, max(safeAreaInsets.trailing, 16))
                .padding(.bottom, max(safeAreaInsets.bottom, 12))
            } else {
                if showsShortcuts {
                    shortcutStrip
                        .padding(.horizontal, 12)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
                if adjustsViewport {
                    viewportAdjustmentPill
                        .padding(.horizontal, 12)
                }
                #if !SCREENSHOTS
                if !screenSharingTipSeen && !pictureInPicture.isActive && !adjustsViewport && !showsShortcuts {
                    ScreenSharingQuickTipBanner(
                        isTrackpadMode: inputMode == .trackpad,
                        isViewOnly: session.isViewOnly,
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
                controlDock(isDeckMode: false)
                    .padding(.leading, pinToTrailingHalf && secondaryStart != nil ? secondaryStart! : max(safeAreaInsets.leading, 12))
                    .padding(.trailing, max(safeAreaInsets.trailing, 12))
                    .padding(.bottom, max(safeAreaInsets.bottom, 10))
                    .frame(maxWidth: .infinity, alignment: pinToTrailingHalf ? .trailing : .center)
            }
        }
    }

    @ViewBuilder
    private func controlDockMiddleButtons(isDeckMode: Bool) -> some View {
        if !session.isViewOnly {
            if !isDeckMode {
                ControlSessionButton(
                    title: "Trackpad",
                    symbol: "rectangle.and.hand.point.up.left",
                    isActive: activeDeckMode == .trackpad
                ) {
                    AppHaptics.selection()
                    showsShortcuts = false
                    adjustsViewport = false
                    deckDragOffset = 0
                    withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.90)) {
                        activeDeckMode = (activeDeckMode == .trackpad) ? nil : .trackpad
                    }
                }
            }

            ControlSessionButton(
                title: "Keyboard",
                symbol: (activeDeckMode == .keyboard || activeDeckMode == .keyboardAndTrackpad || activeDeckMode == .systemKeyboard)
                    ? "keyboard.chevron.compact.down"
                    : "keyboard",
                isActive: activeDeckMode == .keyboard || activeDeckMode == .keyboardAndTrackpad || activeDeckMode == .systemKeyboard
            ) {
                AppHaptics.selection()
                showsShortcuts = false
                adjustsViewport = false
                deckDragOffset = 0
                withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.90)) {
                    activeDeckMode = (activeDeckMode == .keyboard || activeDeckMode == .keyboardAndTrackpad || activeDeckMode == .systemKeyboard) ? nil : .preferredKeyboard
                }
            }
        }

        if session.screens.count > 1 {
            ControlUIKitMenu(accessibilityLabel: String(localized: "Displays")) {
                screenMenuItems
            } label: {
                ControlSessionLabel(title: "Displays", symbol: "display.2")
            }
        }
    }

    /// Unified bottom session bar matching Vamp Sync's modern `chromePill` layout:
    /// labeled `ControlSessionButton` controls inside a dark translucent glass capsule.
    private func controlDock(isDeckMode: Bool) -> some View {
        let endButton = ControlSessionButton(title: "End", symbol: "chevron.left") {
            AppHaptics.selection()
            onClose()
        }
        .accessibilityLabel("End Screen Sharing session")
        .accessibilityHint("Disconnects from your Mac and returns to the Macs list")

        let moreButton = moreOptionsMenu(isDeckMode: isDeckMode) {
            ControlSessionLabel(title: "More", symbol: "ellipsis")
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                endButton.frame(minWidth: 52)
                controlDockMiddleButtons(isDeckMode: isDeckMode).frame(minWidth: 56)
                moreButton.frame(minWidth: 52)
            }

            HStack(spacing: 6) {
                endButton.frame(width: 54)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        controlDockMiddleButtons(isDeckMode: isDeckMode).frame(width: 60)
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

    /// Grouped compact More menu matching Vamp Sync's `mirrorMoreMenu` hierarchy so it never overflows or clips.
    @ControlMenuBuilder
    private var screenMenuItems: [ControlMenuItem] {
        ControlMenuItem.action(
            String(localized: "All displays"),
            systemImage: session.selectedScreenID == nil ? "checkmark" : nil
        ) {
            session.selectScreen(nil)
            viewportZoom = 1.0
            viewportOffset = .zero
        }
        for (index, screen) in session.screens.enumerated() {
            ControlMenuItem.action(
                screen.displayTitle(index: index),
                systemImage: session.selectedScreenID == screen.id ? "checkmark" : nil
            ) {
                session.selectScreen(screen.id)
                viewportZoom = 1.0
                viewportOffset = .zero
            }
        }
    }

    /// Built by UIKit each time the menu opens and never rebuilt while it is open, so
    /// frame/stats updates can no longer reset the menu or collapse the Tools submenu.
    @ControlMenuBuilder
    private func moreOptionsMenuItems(isDeckMode: Bool) -> [ControlMenuItem] {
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
        ControlMenuItem.submenu(String(localized: "Picture"), systemImage: "photo.on.rectangle") {
            ControlMenuItem.action(String(localized: "Fit Display"), systemImage: !fillScreen ? "checkmark" : "rectangle.arrowtriangle.2.inward") {
                fillScreen = false
            }
            ControlMenuItem.action(String(localized: "Fill Screen"), systemImage: fillScreen ? "checkmark" : "rectangle.arrowtriangle.2.outward") {
                fillScreen = true
            }
            ControlMenuItem.action(
                adjustsViewport ? String(localized: "Exit Zoom & Pan") : String(localized: "Zoom & Pan"),
                systemImage: "arrow.up.left.and.arrow.down.right"
            ) {
                AppHaptics.selection()
                showsShortcuts = false
                adjustsViewport.toggle()
                if adjustsViewport {
                    showToast(String(localized: "Zoom & Pan · remote clicks paused until Done"))
                }
            }
            if viewportZoom > 1.01 {
                ControlMenuItem.action(String(localized: "Reset Zoom"), systemImage: "1.magnifyingglass") {
                    AppHaptics.selection()
                    withAnimation(reduceMotion ? nil : .snappy) {
                        viewportZoom = 1.0
                        viewportOffset = .zero
                    }
                }
            }
            ControlMenuItem.action(String(localized: "Refresh Screen"), systemImage: "arrow.clockwise") {
                session.requestFullRefresh()
                showToast(String(localized: "Refreshing screen"))
            }
        }

        ControlMenuItem.submenu(String(localized: "Quality"), systemImage: "speedometer") {
            ControlMenuItem.action(String(localized: "Fastest (Uncapped)"), isChecked: session.qualityMode == .sharp) {
                session.qualityMode = .sharp
            }
            ControlMenuItem.action(String(localized: "Balanced"), isChecked: session.qualityMode == .balanced) {
                session.qualityMode = .balanced
            }
            ControlMenuItem.action(String(localized: "Data Saver (~15 fps)"), isChecked: session.qualityMode == .lowBandwidth) {
                session.qualityMode = .lowBandwidth
            }
        }

        ControlMenuItem.action(
            annotationStore.isVisible ? String(localized: "Hide Markup") : String(localized: "Annotate (Local)"),
            systemImage: annotationStore.isVisible ? "pencil.slash" : "pencil.tip"
        ) {
            AppHaptics.selection()
            annotationStore.isVisible.toggle()
        }
        ControlMenuItem.action(
            String(localized: "Screen AI…"),
            systemImage: "sparkles",
            isDisabled: session.latestFrame == nil
        ) {
            AppHaptics.selection()
            showsScreenAITools = true
        }
        ControlMenuItem.action(String(localized: "Share Screenshot"), systemImage: "square.and.arrow.up") {
            AppHaptics.selection()
            if let frame = session.latestFrame {
                shareScreenshotImage = UIImage(cgImage: frame)
                showsShareSheet = true
            } else {
                showToast(String(localized: "No picture to share yet"))
            }
        }
        if RemotePictureInPictureController.isSupported {
            let lockBlockingPiP = appLockEnabled || appLock.isEnabled || appLock.isLocked
            ControlMenuItem.action(
                pictureInPicture.isActive ? String(localized: "Exit Picture in Picture") : String(localized: "Picture in Picture"),
                systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter",
                isDisabled: !lockBlockingPiP && !pictureInPicture.isPossible && !pictureInPicture.isActive
            ) {
                if lockBlockingPiP {
                    showToast(String(localized: "Picture in Picture is paused while App Lock is enabled"))
                    return
                }
                AppHaptics.selection()
                pictureInPicture.toggle()
            }
        }

        if !session.isViewOnly {
            ControlMenuItem.submenu(String(localized: "Tools"), systemImage: "wrench.and.screwdriver") {
                ControlMenuItem.section {
                    ControlMenuItem.action(
                        dictation.isRecording ? String(localized: "Stop Voice Dictation") : String(localized: "Voice Dictation"),
                        systemImage: dictation.isRecording ? "mic.fill" : "mic"
                    ) {
                        AppHaptics.selection()
                        dictation.toggle()
                    }
                    if !isDeckMode {
                        ControlMenuItem.action(
                            showsShortcuts ? String(localized: "Hide Mac Shortcuts") : String(localized: "Mac Shortcuts"),
                            systemImage: "command"
                        ) {
                            AppHaptics.selection()
                            adjustsViewport = false
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { showsShortcuts.toggle() }
                        }
                    }
                    ControlMenuItem.action(
                        isFullScreenTrackpadOnly ? String(localized: "Exit Full-Screen Trackpad") : String(localized: "Full-Screen Trackpad"),
                        systemImage: "rectangle.and.hand.point.up.left"
                    ) {
                        AppHaptics.selection()
                        activeDeckMode = nil
                        showsShortcuts = false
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
                        if isSimulatorTouchMode && inputMode != .direct {
                            storedInputMode = InputMode.direct.rawValue
                        }
                        showToast(isSimulatorTouchMode
                                  ? String(localized: "Simulator Touch on · 1-finger drag swipes directly")
                                  : String(localized: "Simulator Touch off"))
                    }
                    let biometry = MacUnlockCredentialStore.currentBiometry
                    ControlMenuItem.action(
                        String(localized: "Unlock Mac with \(biometry.displayName)"),
                        systemImage: biometry.symbolName,
                        isDisabled: isBiometricUnlocking
                    ) {
                        Task { await triggerBiometricMacUnlock() }
                    }
                    ControlMenuItem.action(String(localized: "Paste from iPhone (⌘V)"), systemImage: "doc.on.clipboard.fill") {
                        pasteFromPhoneToMac()
                    }
                    ControlMenuItem.action(String(localized: "Send Clipboard to Mac"), systemImage: "doc.on.clipboard") {
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            session.sendClipboard(text)
                            showToast(String(localized: "Copied to Mac clipboard · tap ⌘V to paste"))
                        } else {
                            showToast(String(localized: "Clipboard is empty"))
                        }
                    }
                }
                ControlMenuItem.section {
                    ControlMenuItem.action(String(localized: "Lock Mac"), systemImage: "lock") {
                        session.sendKeyCombo(
                            keySym: 0x71,
                            modifiers: [RFBKeySymMapper.controlLeft, RFBKeySymMapper.commandLeft]
                        )
                        showToast(String(localized: "Locked Mac screen"))
                    }
                    ControlMenuItem.action(String(localized: "Sleep Mac Display"), systemImage: "moon.zzz") {
                        session.sendKeyCombo(
                            keySym: 0x71,
                            modifiers: [RFBKeySymMapper.controlLeft, RFBKeySymMapper.commandLeft]
                        )
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            session.sendKeyCombo(keySym: RFBKeySymMapper.escape)
                        }
                        showToast(String(localized: "Locked & slept Mac display"))
                    }
                }
            }
        }

        if session.screens.count > 1 {
            ControlMenuItem.submenu(String(localized: "Displays"), systemImage: "display.2") {
                screenMenuItems
            }
        }

        ControlMenuItem.action(String(localized: "Mouse & Keyboard"), systemImage: "magicmouse") {
            showsBluetoothStatus = true
        }
        ControlMenuItem.action(
            session.isViewOnly ? String(localized: "Enable Control") : String(localized: "View Only"),
            systemImage: session.isViewOnly ? "hand.tap" : "eye"
        ) {
            session.isViewOnly.toggle()
            showToast(session.isViewOnly ? String(localized: "View Only enabled") : String(localized: "Control enabled"))
        }
        ControlMenuItem.action(
            showsStats ? String(localized: "Hide Stats") : String(localized: "Show Stats"),
            systemImage: "gauge.with.dots.needle.67percent"
        ) { showsStats.toggle() }
        if !isDeckMode {
            ControlMenuItem.action(String(localized: "Hide Controls"), systemImage: "eye.slash") {
                adjustsViewport = false
                showsShortcuts = false
                activeDeckMode = nil
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { controlsHidden = true }
                showToast(String(localized: "Controls hidden · tap the bottom-right eye icon to show"))
            }
        }
        ControlMenuItem.action(String(localized: "Controls & Help"), systemImage: "questionmark.circle") {
            AppHaptics.selection()
            screenSharingTipSeen = true
            showsControlsHelp = true
        }
        ControlMenuItem.section {
            ControlMenuItem.action(String(localized: "End Session"), systemImage: "xmark.circle", isDestructive: true) {
                AppHaptics.selection()
                onClose()
            }
        }
    }

    private func moreOptionsMenu<LabelContent: View>(
        isDeckMode: Bool,
        @ViewBuilder label: () -> LabelContent
    ) -> some View {
        ControlUIKitMenu(accessibilityLabel: String(localized: "More options")) {
            moreOptionsMenuItems(isDeckMode: isDeckMode)
        } label: {
            label()
        }
    }

    private var rfbUnlockHostKey: String {
        "rfb:\(currentHost.id.uuidString)"
    }

    @MainActor
    private func triggerBiometricMacUnlock() async {
        guard !session.isViewOnly else {
            showToast(String(localized: "View Only is on — tap VIEW ONLY at the top to enable control"))
            return
        }
        guard !isBiometricUnlocking else { return }
        let biometry = MacUnlockCredentialStore.currentBiometry

        let hasExplicitSaved = MacUnlockCredentialStore.hasSavedPassword(for: rfbUnlockHostKey)
        let hasMacAccountPassword = currentHost.authMode == .macAccount && !activeCredentials.password.isEmpty

        if !hasExplicitSaved && !hasMacAccountPassword {
            biometricUnlockPasswordDraft = ""
            showsBiometricUnlockSetup = true
            return
        }

        isBiometricUnlocking = true
        defer { isBiometricUnlocking = false }

        do {
            let password: String
            if hasExplicitSaved {
                password = try await MacUnlockCredentialStore.authenticateAndLoadPassword(
                    for: rfbUnlockHostKey,
                    macName: currentHost.displayName
                )
            } else {
                try await MacUnlockCredentialStore.authenticateDeviceOwner(reason: "Unlock \(currentHost.displayName)")
                password = activeCredentials.password
            }
            guard !password.isEmpty else { return }
            AppHaptics.selection()
            await sendLockScreenPassword(password)
            showToast("Sent unlock via \(biometry.displayName)")
        } catch MacUnlockCredentialStore.AuthError.cancelled {
            // Dismissed by user.
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func saveAndSubmitRFBBiometricPassword() {
        let password = biometricUnlockPasswordDraft
        guard !password.isEmpty else { return }
        let biometry = MacUnlockCredentialStore.currentBiometry
        Task { @MainActor in
            do {
                if MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                    try await MacUnlockCredentialStore.authenticateDeviceOwner(
                        reason: "Save password for \(biometry.displayName) Unlock on \(currentHost.displayName)"
                    )
                }
                biometricUnlockPasswordDraft = ""
                showsBiometricUnlockSetup = false
                _ = MacUnlockCredentialStore.savePassword(password, for: rfbUnlockHostKey)
                AppHaptics.selection()
                await sendLockScreenPassword(password)
                showToast("Saved for \(biometry.displayName) & sent unlock")
            } catch MacUnlockCredentialStore.AuthError.cancelled {
                // Keep sheet open.
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    @MainActor
    private func pasteFromPhoneToMac() {
        guard !session.isViewOnly else {
            showToast(String(localized: "View Only is on — tap VIEW ONLY at the top to enable control"))
            return
        }
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showToast(String(localized: "Clipboard is empty"))
            return
        }
        AppHaptics.selection()
        session.sendClipboard(text)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(70))
            session.sendKeyCombo(keySym: 0x76, modifiers: [RFBKeySymMapper.commandLeft])
            showToast(String(localized: "Pasted from iPhone"))
        }
    }

    private func sendLockScreenPassword(_ password: String) async {
        session.sendText(password)
        try? await Task.sleep(for: .milliseconds(60))
        session.sendKeyCombo(keySym: RFBKeySymMapper.returnKey)
    }

    private var shortcutStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                let biometry = MacUnlockCredentialStore.currentBiometry
                macShortcutChip("Unlock (\(biometry.displayName))", icon: biometry.symbolName) {
                    Task { await triggerBiometricMacUnlock() }
                }
                macShortcutChip("Mission Control", icon: "macwindow.on.rectangle") {
                    session.sendKeyCombo(keySym: RFBKeySymMapper.upArrow, modifiers: [RFBKeySymMapper.controlLeft])
                }
                macShortcutChip("Space ←", accessibilityName: "Previous Desktop", icon: "chevron.left.2") {
                    session.sendKeyCombo(keySym: RFBKeySymMapper.leftArrow, modifiers: [RFBKeySymMapper.controlLeft])
                }
                macShortcutChip("Space →", accessibilityName: "Next Desktop", icon: "chevron.right.2") {
                    session.sendKeyCombo(keySym: RFBKeySymMapper.rightArrow, modifiers: [RFBKeySymMapper.controlLeft])
                }
                macShortcutChip("Paste iPhone", accessibilityName: "Paste from iPhone", icon: "doc.on.clipboard.fill") {
                    pasteFromPhoneToMac()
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
                macShortcutChip("Esc", accessibilityName: "Escape", icon: "escape") {
                    session.sendKeyCombo(keySym: RFBKeySymMapper.escape)
                }
                macShortcutChip("Lock Mac", icon: "lock", isCaution: true) {
                    session.sendKeyCombo(
                        keySym: 0x71,
                        modifiers: [RFBKeySymMapper.controlLeft, RFBKeySymMapper.commandLeft]
                    )
                    showToast(String(localized: "Sent Lock Screen shortcut"))
                }
                macShortcutChip("Sleep Display", icon: "moon.zzz", isCaution: true) {
                    session.sendKeyCombo(
                        keySym: 0x71,
                        modifiers: [RFBKeySymMapper.controlLeft, RFBKeySymMapper.commandLeft]
                    )
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(350))
                        session.sendKeyCombo(keySym: RFBKeySymMapper.escape)
                    }
                    showToast(String(localized: "Locked & slept Mac display"))
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private func macShortcutChip(
        _ title: LocalizedStringKey,
        accessibilityName: LocalizedStringKey? = nil,
        icon: String,
        isCaution: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            guard !session.isViewOnly else {
                showToast(String(localized: "View Only is on — tap VIEW ONLY at the top to enable control"))
                return
            }
            AppHaptics.selection()
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.caption2.weight(.semibold))
                Text(title).font(.caption2.weight(.semibold).monospaced())
            }
            .foregroundStyle(isCaution ? ControlDesign.caution : ControlDesign.chrome)
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .controlGlass(radius: 19, interactive: true, emphasis: .control)
            .controlHitTarget()
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityLabel(Text(accessibilityName ?? title))
    }

    private var activeDeckBinding: Binding<ControlDeckSurfaceMode>? {
        guard let current = activeDeckMode else { return nil }
        return Binding(
            get: { activeDeckMode ?? current },
            set: { activeDeckMode = $0 }
        )
    }

    /// Normalizes RFB pixel deltas against a 1512pt MacBook Pro width so 1x, 2x Retina,
    /// and 5K Studio Displays track at the same physical speed across the screen.
    private var rfbTrackpadDisplayScale: Double {
        let width = Double(session.visibleDesktopRect.width)
        guard width > 0 else { return 1.0 }
        return min(max(width / 1512.0, 0.85), 2.5)
    }

    private func screenSharingInputDeck(
        style: ControlDeckLayoutStyle,
        mode: Binding<ControlDeckSurfaceMode>,
        isCompactHeight: Bool,
        composerBarInsets: EdgeInsets = EdgeInsets(),
        maxSheetHeight: CGFloat? = nil,
        preferredTrackpadHeight: CGFloat? = nil
    ) -> some View {
        let initialLatched: KeyboardModifierFlags = {
            #if SCREENSHOTS
            if UserDefaults.standard.bool(forKey: "VampScreenshotLatchedCommand") {
                return [.command]
            }
            #endif
            return []
        }()
        return ControlInputDeckView(
            mode: mode,
            draft: $composerDraft,
            macName: currentHost.displayName,
            hostIdentifier: currentHost.id.uuidString,
            style: style,
            isInputEnabled: isConnected && !session.isViewOnly,
            isCompactHeight: isCompactHeight,
            composerBarInsets: composerBarInsets,
            maxSheetHeight: maxSheetHeight,
            isDictating: dictation.isRecording,
            trackpadSensitivity: bluetoothInput.mouseSensitivity,
            appliesFullTrackpadAcceleration: true,
            preferredTrackpadHeight: preferredTrackpadHeight,
            initialLatchedModifiers: initialLatched,
            onSendKey: { keyCode, modifiers in
                session.sendMacKeyTap(keyCode: keyCode, modifiers: modifiers)
            },
            onSendText: { text in
                session.sendText(text)
            },
            onPasteClipboard: {
                pasteFromPhoneToMac()
            },
            onToggleDictation: {
                guard !session.isViewOnly else {
                    showToast(String(localized: "View Only is on — tap VIEW ONLY at the top to enable control"))
                    return
                }
                dictation.toggle()
            },
            onTrackpadMove: { dx, dy in
                let scale = rfbTrackpadDisplayScale
                session.sendPointerDelta(dx: dx * scale, dy: dy * scale)
            },
            onTrackpadLeftClick: {
                session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
            },
            onTrackpadDoubleClick: {
                session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
                session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.left)
            },
            onTrackpadRightClick: {
                session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.right)
            },
            onTrackpadMiddleClick: {
                session.sendClickAtCurrentPosition(buttonMask: RFBMouseButtonMask.middle)
            },
            onTrackpadScroll: { dx, dy in
                session.sendScroll(deltaX: dx * 0.35, deltaY: dy * 0.35)
            },
            onTrackpadDragStart: {
                session.setPointerButton(RFBMouseButtonMask.left, down: true)
            },
            onTrackpadDragEnd: {
                session.setPointerButton(RFBMouseButtonMask.left, down: false)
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
                        onClose()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(ControlDesign.endInk)
                            .frame(width: 32, height: 34)
                            .background(ControlDesign.endFill, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(ControlPressStyle())
                    .accessibilityLabel("End Screen Sharing session")

                    moreOptionsMenu(isDeckMode: true) {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(ControlDesign.chrome.opacity(0.86))
                            .frame(width: 32, height: 34)
                            .contentShape(Circle())
                    }
                }
            }
        }
    }

    // MARK: - Connecting / Error State

    private struct ErrorRecoveryPlan {
        let icon: String
        let title: LocalizedStringKey
        let detail: String
        let tip: LocalizedStringKey
        let editIsPrimary: Bool
        let offersOpenSettings: Bool
        let offersCopySSHKey: Bool
        let isMidSessionDrop: Bool
    }

    private func classifyRFBError(_ message: String) -> ErrorRecoveryPlan {
        let lower = message.lowercased()
        if didMarkConnected && (lower.contains("closed") || lower.contains("reset")) {
            return ErrorRecoveryPlan(
                icon: "wifi.slash",
                title: "Disconnected from \(currentHost.displayName)",
                detail: message,
                tip: currentHost.usesSSHTunnel
                    ? "Your SSH tunnel or network dropped. Make sure your Mac is awake and tap Reconnect."
                    : "Your Mac may have gone to sleep or your network changed. Tap Reconnect to resume.",
                editIsPrimary: false,
                offersOpenSettings: false,
                offersCopySSHKey: false,
                isMidSessionDrop: true
            )
        }
        if lower.contains("vnc password") || lower.contains("does not have vnc password") {
            return ErrorRecoveryPlan(
                icon: "key.slash",
                title: "VNC Password isn’t enabled on this Mac",
                detail: message,
                tip: "Tap Edit Credentials and switch to Mac Account (recommended), or enable legacy VNC password under macOS Screen Sharing → ⓘ.",
                editIsPrimary: true,
                offersOpenSettings: false,
                offersCopySSHKey: false,
                isMidSessionDrop: false
            )
        }
        if lower.contains("sign-in") || lower.contains("username") || lower.contains("password") || lower.contains("authentication") {
            return ErrorRecoveryPlan(
                icon: "person.badge.key",
                title: "Mac sign-in rejected",
                detail: message,
                tip: currentHost.authMode == .macAccount
                    ? "Use your Mac’s short account name (Finder → Go → Home ⇧⌘H, or `whoami` in Terminal) — not your Apple Account email — and confirm your user is allowed in Screen Sharing → ⓘ."
                    : "Verify your VNC password in macOS Screen Sharing → ⓘ → Computer Settings, or switch to Mac Account sign-in.",
                editIsPrimary: true,
                offersOpenSettings: false,
                offersCopySSHKey: false,
                isMidSessionDrop: false
            )
        }
        if lower.contains("public") || lower.contains("blocked") {
            return ErrorRecoveryPlan(
                icon: "lock.shield",
                title: "Direct public connection blocked",
                detail: message,
                tip: "Use a local LAN IP, your private Tailscale 100.x IP, or tap Edit Connection to enable an encrypted SSH tunnel.",
                editIsPrimary: true,
                offersOpenSettings: false,
                offersCopySSHKey: false,
                isMidSessionDrop: false
            )
        }
        if lower.contains("refused") || lower.contains("5900") {
            return ErrorRecoveryPlan(
                icon: "display.trianglebadge.exclamationmark",
                title: "Screen Sharing appears off on \(currentHost.displayName)",
                detail: message,
                tip: "On your Mac, open System Settings → General → Sharing and turn on Screen Sharing (if Remote Management is on, turn it off first).",
                editIsPrimary: false,
                offersOpenSettings: false,
                offersCopySSHKey: false,
                isMidSessionDrop: false
            )
        }
        if lower.contains("timed out") || lower.contains("no route") || lower.contains("resolve") || lower.contains("reach") {
            let tip: LocalizedStringKey = currentHost.isTailscale
                ? "Confirm Tailscale is connected on both this device and your Mac, and your Mac is awake."
                : "Make sure your Mac is awake on the same Wi-Fi, and Local Network is allowed in iOS Settings → Vamp Control."
            return ErrorRecoveryPlan(
                icon: "wifi.exclamationmark",
                title: "Couldn’t reach \(currentHost.displayName)",
                detail: message,
                tip: tip,
                editIsPrimary: false,
                offersOpenSettings: !currentHost.isTailscale,
                offersCopySSHKey: false,
                isMidSessionDrop: false
            )
        }
        return ErrorRecoveryPlan(
            icon: "exclamationmark.triangle",
            title: "Couldn’t connect to \(currentHost.displayName)",
            detail: message,
            tip: "Check that Screen Sharing is enabled on your Mac and both devices share Wi-Fi or Tailscale, or open the Setup & Fixes guide.",
            editIsPrimary: false,
            offersOpenSettings: false,
            offersCopySSHKey: false,
            isMidSessionDrop: false
        )
    }

    private func classifySSHError(_ message: String) -> ErrorRecoveryPlan {
        let lower = message.lowercased()
        let usesKey = currentHost.sshTunnel?.usePublicKeyAuth ?? true
        if lower.contains("sign-in") || lower.contains("authentication") {
            return ErrorRecoveryPlan(
                icon: "key.fill",
                title: "SSH sign-in failed",
                detail: message,
                tip: usesKey
                    ? "Confirm Remote Login is enabled in macOS Sharing settings, your SSH username is your Mac short name (`whoami`), and Vamp Control’s public key is in ~/.ssh/authorized_keys."
                    : "Verify your SSH username and password under Edit Connection, or switch to Ed25519 Key auth.",
                editIsPrimary: !usesKey,
                offersOpenSettings: false,
                offersCopySSHKey: usesKey,
                isMidSessionDrop: false
            )
        }
        if lower.contains("port forward") || lower.contains("refused") && lower.contains("5900") {
            return ErrorRecoveryPlan(
                icon: "display.trianglebadge.exclamationmark",
                title: "SSH connected, but Screen Sharing refused",
                detail: message,
                tip: "SSH reached your Mac, but port 5900 refused forwarding. Turn on Screen Sharing in System Settings → General → Sharing.",
                editIsPrimary: false,
                offersOpenSettings: false,
                offersCopySSHKey: false,
                isMidSessionDrop: false
            )
        }
        if lower.contains("refused") {
            return ErrorRecoveryPlan(
                icon: "terminal",
                title: "Remote Login (SSH) appears off",
                detail: message,
                tip: "On your Mac, open System Settings → General → Sharing and turn on Remote Login (click ⓘ to confirm your user is allowed).",
                editIsPrimary: false,
                offersOpenSettings: false,
                offersCopySSHKey: false,
                isMidSessionDrop: false
            )
        }
        return ErrorRecoveryPlan(
            icon: "lock.trianglebadge.exclamationmark",
            title: "SSH Tunnel Failed",
            detail: message,
            tip: "Check your SSH host, port, and credentials under Edit Connection — or skip SSH if you’re on home Wi-Fi or Tailscale.",
            editIsPrimary: false,
            offersOpenSettings: false,
            offersCopySSHKey: false,
            isMidSessionDrop: false
        )
    }

    private func connectionOverlay(safeAreaInsets: EdgeInsets) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                if let sshTunnelError {
                    let plan = classifySSHError(sshTunnelError)
                    errorCard(plan: plan, isHostKeyMismatch: sshHostKeyMismatch != nil)
                } else {
                    switch session.state {
                    case .connecting, .authenticating:
                        ProgressView()
                            .scaleEffect(1.2)
                            .tint(ControlDesign.chrome)
                        Text(sshTunnelStatus ?? (session.state == .authenticating ? "Signing in to \(currentHost.displayName)…" : "Connecting to \(currentHost.displayName)…"))
                            .font(.headline)
                            .foregroundStyle(ControlDesign.chrome)
                            .accessibilityAddTraits(.isHeader)
                        Text("\(activeEndpointDisplay) · \(currentHost.usesSSHTunnel ? "SSH Tunnel → RFB" : "Screen Sharing (RFB)")")
                            .font(.caption.monospaced())
                            .foregroundStyle(ControlDesign.chrome.opacity(0.68))
                            .multilineTextAlignment(.center)
                        Button {
                            onClose()
                        } label: {
                            ControlCapsule(title: "Cancel", height: ControlDesign.buttonHeight)
                        }
                        .buttonStyle(ControlPressStyle())
                        .padding(.top, 6)

                    case .disconnected:
                        if hasAttemptedConnection {
                            let plan = ErrorRecoveryPlan(
                                icon: "wifi.slash",
                                title: "Disconnected from \(currentHost.displayName)",
                                detail: String(localized: "The Screen Sharing session ended."),
                                tip: "Tap Reconnect to resume, or return to your Macs list.",
                                editIsPrimary: false,
                                offersOpenSettings: false,
                                offersCopySSHKey: false,
                                isMidSessionDrop: true
                            )
                            errorCard(plan: plan, isHostKeyMismatch: false)
                        } else {
                            ProgressView().scaleEffect(1.2).tint(ControlDesign.chrome)
                            Text("Connecting to \(currentHost.displayName)…")
                                .font(.headline)
                                .foregroundStyle(ControlDesign.chrome)
                        }

                    case .failed(let message):
                        errorCard(plan: classifyRFBError(message), isHostKeyMismatch: false)

                    case .connected:
                        EmptyView()
                    }
                }
            }
            .frame(maxWidth: 440)
            .padding(.horizontal, 24)
            .padding(.top, max(safeAreaInsets.top, 24) + 32)
            .padding(.bottom, max(safeAreaInsets.bottom, 24) + 16)
            .frame(maxWidth: .infinity, minHeight: 420)
        }
        .background { if isPaper { ControlPaper() } else { ControlDesign.canvas.ignoresSafeArea() } }
    }

    @ViewBuilder
    private func errorCard(plan: ErrorRecoveryPlan, isHostKeyMismatch: Bool) -> some View {
        VStack(spacing: 16) {
            Image(systemName: plan.icon)
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(ControlDesign.caution)
                .accessibilityHidden(true)

            Text(plan.title)
                .font(.headline)
                .foregroundStyle(ControlDesign.chrome)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            Text(plan.detail)
                .font(.subheadline)
                .foregroundStyle(ControlDesign.chrome.opacity(0.78))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lightbulb.fill")
                    .font(.footnote)
                    .foregroundStyle(ControlDesign.caution)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                Text(plan.tip)
                    .font(.footnote)
                    .foregroundStyle(ControlDesign.chrome.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
            .accessibilityElement(children: .combine)

            if isHostKeyMismatch {
                ControlPrimaryButton(title: "Review & Trust New Host Key", symbol: "checkmark.shield", fillsWidth: true) {
                    showsTrustHostKeyConfirm = true
                }
            } else if plan.editIsPrimary {
                ControlPrimaryButton(title: "Edit Connection", symbol: "slider.horizontal.3", fillsWidth: true) {
                    showsCredentialsEditor = true
                }
                HStack(spacing: 10) {
                    Button {
                        Task { await startConnection() }
                    } label: {
                        ControlCapsule(title: "Try Again", symbol: "arrow.clockwise", height: ControlDesign.buttonHeight)
                    }
                    .buttonStyle(ControlPressStyle())

                    Button {
                        guideInitialTopic = .troubleshooting
                        showsFullGuide = true
                    } label: {
                        ControlCapsule(title: "Setup & Fixes", symbol: "book", height: ControlDesign.buttonHeight)
                    }
                    .buttonStyle(ControlPressStyle())
                }
            } else {
                ControlPrimaryButton(
                    title: plan.isMidSessionDrop ? "Reconnect" : "Try Again",
                    symbol: "arrow.clockwise",
                    fillsWidth: true
                ) {
                    Task { await startConnection() }
                }

                HStack(spacing: 10) {
                    Button {
                        showsCredentialsEditor = true
                    } label: {
                        ControlCapsule(title: "Edit Connection", symbol: "slider.horizontal.3", height: ControlDesign.buttonHeight)
                    }
                    .buttonStyle(ControlPressStyle())

                    if plan.offersCopySSHKey {
                        Button {
                            UIPasteboard.general.string = SSHTunnelKeyStore.authorizedKeysLine()
                            AppHaptics.selection()
                            showToast(String(localized: "Public key copied"))
                        } label: {
                            ControlCapsule(title: "Copy SSH Key", symbol: "key.fill", height: ControlDesign.buttonHeight)
                        }
                        .buttonStyle(ControlPressStyle())
                    } else if plan.offersOpenSettings {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        } label: {
                            ControlCapsule(title: "iOS Settings", symbol: "gear", height: ControlDesign.buttonHeight)
                        }
                        .buttonStyle(ControlPressStyle())
                    } else {
                        Button {
                            guideInitialTopic = .troubleshooting
                            showsFullGuide = true
                        } label: {
                            ControlCapsule(title: "Setup & Fixes", symbol: "book", height: ControlDesign.buttonHeight)
                        }
                        .buttonStyle(ControlPressStyle())
                    }
                }
            }

            if plan.offersCopySSHKey || plan.offersOpenSettings {
                Button {
                    guideInitialTopic = .troubleshooting
                    showsFullGuide = true
                } label: {
                    Label("Open Setup & Fixes Guide", systemImage: "book")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ControlDesign.chrome.opacity(0.8))
                        .frame(minHeight: ControlDesign.minTouchTarget)
                }
                .buttonStyle(.plain)
            }

            Button {
                onClose()
            } label: {
                Text("Back to Macs")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.72))
                    .frame(minHeight: 44)
                    .padding(.horizontal, 16)
            }
            .buttonStyle(.plain)
        }
    }

    private func startConnection() async {
        hasAttemptedConnection = true
        sshTunnelError = nil
        sshTunnelStatus = nil
        sshHostKeyMismatch = nil
        sshTunnelForwarder?.stop()
        sshTunnelForwarder = nil

        if let tunnel = currentHost.sshTunnel, tunnel.enabled {
            sshTunnelStatus = String(localized: "Opening SSH tunnel to \(tunnel.sshHost)…")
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
                if case SSHTunnelError.hostKeyMismatch(let expected, let actual) = error {
                    sshHostKeyMismatch = (expected, actual, tunnel.sshHost, tunnel.sshPort)
                }
                sshTunnelError = error.localizedDescription
                forwarder.stop()
                sshTunnelForwarder = nil
            }
        } else {
            session.connect(
                host: effectiveHostname,
                port: effectivePort,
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

    private func clampedViewportOffset(
        _ proposed: CGSize,
        zoom: CGFloat,
        in container: CGSize,
        pictureRect: CGRect? = nil
    ) -> CGSize {
        guard zoom > 1 else { return .zero }
        let content = pictureRect ?? CGRect(origin: .zero, size: container)
        let center = CGPoint(x: container.width / 2, y: container.height / 2)

        func clampAxis(_ value: CGFloat, min edgeMin: CGFloat, max edgeMax: CGFloat, viewport: CGFloat, center: CGFloat) -> CGFloat {
            let scaledMin = center + (edgeMin - center) * zoom
            let scaledMax = center + (edgeMax - center) * zoom
            if scaledMax - scaledMin <= viewport {
                return viewport / 2 - (scaledMin + scaledMax) / 2
            }
            return min(max(value, viewport - scaledMax), -scaledMin)
        }

        return CGSize(
            width: clampAxis(proposed.width, min: content.minX, max: content.maxX, viewport: container.width, center: center.x),
            height: clampAxis(proposed.height, min: content.minY, max: content.maxY, viewport: container.height, center: center.y)
        )
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { toastMessage = text }
        UIAccessibility.post(notification: .announcement, argument: text)
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { toastMessage = nil }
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
    var onThreeFingerSwipe: (UISwipeGestureRecognizer.Direction) -> Void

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

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.releaseActiveDrag()
        for recognizer in uiView.gestureRecognizers ?? [] {
            recognizer.delegate = nil
            uiView.removeGestureRecognizer(recognizer)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ScreenSharingTrackpadOverlay
        private var lastPan: CGPoint = .zero
        private var lastLongPressTime: TimeInterval = 0
        private var lastScroll: CGPoint = .zero
        private var lastHover: CGPoint?
        private var isDragging = false
        private var didFireThreeFingerSwipe = false
        private weak var singlePanGR: UIPanGestureRecognizer?
        private weak var scrollPanGR: UIPanGestureRecognizer?
        private weak var threeFingerPanGR: UIPanGestureRecognizer?

        func releaseActiveDrag() {
            if isDragging {
                isDragging = false
                parent.onDragEnd()
            }
        }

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
            singlePanGR = pan

            let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
            scroll.minimumNumberOfTouches = 2
            scroll.maximumNumberOfTouches = 2
            scrollPanGR = scroll

            let threeFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleThreeFingerPan(_:)))
            threeFingerPan.minimumNumberOfTouches = 3
            threeFingerPan.maximumNumberOfTouches = 3
            threeFingerPanGR = threeFingerPan

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.45

            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))

            [tap, doubleTap, twoTap, pan, scroll, threeFingerPan, longPress, hover].forEach {
                $0.delegate = self
                view.addGestureRecognizer($0)
            }
        }

        @objc private func handleTap() { parent.onLeftClick() }
        @objc private func handleDoubleTap() { parent.onDoubleClick() }
        @objc private func handleRightTap() { parent.onRightClick() }

        @objc private func handleThreeFingerPan(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .began:
                didFireThreeFingerSwipe = false
                if let p = singlePanGR, p.state == .began || p.state == .changed {
                    p.isEnabled = false; p.isEnabled = true
                }
                if let s = scrollPanGR, s.state == .began || s.state == .changed {
                    s.isEnabled = false; s.isEnabled = true
                }
            case .changed:
                guard !didFireThreeFingerSwipe else { return }
                let t = gr.translation(in: view)
                guard hypot(t.x, t.y) >= 34 else { return }
                didFireThreeFingerSwipe = true
                let direction: UISwipeGestureRecognizer.Direction = abs(t.x) > abs(t.y)
                    ? (t.x < 0 ? .left : .right)
                    : (t.y < 0 ? .up : .down)
                parent.onThreeFingerSwipe(direction)
            default:
                didFireThreeFingerSwipe = false
            }
        }

        @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .began:
                lastPan = .zero
            case .changed:
                let t = gr.translation(in: view)
                let rawDx = Double(t.x - lastPan.x)
                let rawDy = Double(t.y - lastPan.y)
                lastPan = t
                guard rawDx != 0 || rawDy != 0 else { return }
                let vel = gr.velocity(in: view)
                let speed = hypot(Double(vel.x), Double(vel.y))
                let gain = ControlTrackpadDynamics.gain(
                    velocityPointsPerSecond: speed,
                    userSensitivity: parent.sensitivity,
                    appliesFullAcceleration: true
                )
                parent.onMoveDelta(rawDx * gain, rawDy * gain)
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
                let scrollGain = max(0.75, min(sqrt(max(parent.sensitivity, 0.25)), 1.6))
                let dx = Double(-(t.x - lastScroll.x)) * scrollGain
                let dy = Double(t.y - lastScroll.y) * scrollGain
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
                lastLongPressTime = ProcessInfo.processInfo.systemUptime
                parent.onDragStart()
            case .changed:
                guard isDragging else { return }
                let loc = gr.location(in: view)
                let now = ProcessInfo.processInfo.systemUptime
                let dt = max(now - lastLongPressTime, 1.0 / 120.0)
                let rawDx = Double(loc.x - lastPan.x)
                let rawDy = Double(loc.y - lastPan.y)
                lastPan = loc
                lastLongPressTime = now
                guard rawDx != 0 || rawDy != 0 else { return }
                let speed = hypot(rawDx, rawDy) / dt
                let gain = ControlTrackpadDynamics.gain(
                    velocityPointsPerSecond: speed,
                    userSensitivity: parent.sensitivity,
                    appliesFullAcceleration: true
                )
                parent.onMoveDelta(rawDx * gain, rawDy * gain)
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
            if gestureRecognizer === threeFingerPanGR || otherGestureRecognizer === threeFingerPanGR {
                return true
            }
            return false
        }
    }
}

/// Sheet for entering or editing macOS Screen Sharing credentials, endpoint, and SSH tunnel settings.
struct ScreenSharingCredentialsSheet: View {
    let host: SavedScreenSharingHost
    let initialPassword: String
    var allowsEditingEndpoint: Bool = true
    var onSaveOnly: ((SavedScreenSharingHost, String) -> Void)? = nil
    let onConnect: (SavedScreenSharingHost, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var displayName: String
    @State private var address: String
    @State private var authMode: RFBAuthMode
    @State private var username: String
    @State private var password: String
    @State private var showPassword = false
    @State private var remembersPassword: Bool
    @State private var viewOnly: Bool
    @State private var showsConnectionOptions: Bool
    @State private var useSSHTunnel: Bool
    @State private var sshHost: String
    @State private var sshPort: String
    @State private var sshUsername: String
    @State private var sshUseKeyAuth: Bool
    @State private var sshPassword: String
    @State private var showSSHPassword = false
    @State private var copiedSSHKey = false
    @State private var copiedSSHKeyTask: Task<Void, Never>?
    @FocusState private var focusedField: Field?

    private enum Field { case displayName, address, username, password, sshHost, sshUsername, sshPort, sshPassword }

    init(
        host: SavedScreenSharingHost,
        initialPassword: String = "",
        allowsEditingEndpoint: Bool = true,
        onSaveOnly: ((SavedScreenSharingHost, String) -> Void)? = nil,
        onConnect: @escaping (SavedScreenSharingHost, String) -> Void
    ) {
        self.host = host
        self.initialPassword = initialPassword
        self.allowsEditingEndpoint = allowsEditingEndpoint
        self.onSaveOnly = onSaveOnly
        self.onConnect = onConnect
        let formattedAddress = host.port == 5900 ? host.hostname : "\(host.hostname):\(host.port)"
        let existingTunnel = host.sshTunnel
        _displayName = State(initialValue: host.displayName)
        _address = State(initialValue: formattedAddress)
        _authMode = State(initialValue: host.authMode)
        _username = State(initialValue: host.username)
        _password = State(initialValue: initialPassword)
        _remembersPassword = State(initialValue: host.remembersPassword)
        _viewOnly = State(initialValue: host.viewOnly)
        _showsConnectionOptions = State(initialValue: existingTunnel?.enabled == true)
        _useSSHTunnel = State(initialValue: existingTunnel?.enabled == true)
        _sshHost = State(initialValue: existingTunnel?.sshHost ?? "")
        _sshPort = State(initialValue: String(existingTunnel?.sshPort ?? 22))
        _sshUsername = State(initialValue: existingTunnel?.sshUsername ?? "")
        _sshUseKeyAuth = State(initialValue: existingTunnel?.usePublicKeyAuth ?? true)
        _sshPassword = State(initialValue: SSHTunnelKeyStore.loadSSHPassword(for: host.id) ?? "")
    }

    private var parsedSSHPort: UInt16? {
        let trimmed = sshPort.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 22 }
        guard let port = UInt16(trimmed), port > 0 else { return nil }
        return port
    }

    private var effectiveSSHUsername: String {
        let explicit = sshUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return explicit }
        return authMode == .macAccount ? username.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    private var canSubmit: Bool {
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
            let rawSSH = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawSSH.isEmpty && SavedScreenSharingHost.parseAddress(rawSSH) == nil { return false }
            guard parsedSSHPort != nil, !effectiveSSHUsername.isEmpty else { return false }
            if !sshUseKeyAuth && sshPassword.isEmpty { return false }
        }
        return true
    }

    private var authHint: LocalizedStringKey {
        switch authMode {
        case .macAccount:
            "Use your Mac’s short account username (Finder → Go → Home ⇧⌘H, or `whoami` in Terminal) — not your Apple Account email."
        case .vncPassword:
            "Only if you enabled “VNC viewers may control screen with password” in macOS Screen Sharing → ⓘ (up to 8 characters)."
        case .none:
            "Only for passwordless third-party VNC servers on a trusted private network."
        }
    }

    private var missingPrompt: LocalizedStringKey {
        if SavedScreenSharingHost.parseAddress(address) == nil {
            return "Enter a valid Mac IP, .local hostname, or Tailscale address."
        }
        if authMode == .macAccount && username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter your Mac’s short username to connect."
        }
        if authMode != .none && password.isEmpty {
            return authMode == .macAccount ? "Enter your Mac login password to connect." : "Enter your VNC password to connect."
        }
        if useSSHTunnel {
            if parsedSSHPort == nil { return "Enter a valid SSH port (1–65535)." }
            if effectiveSSHUsername.isEmpty { return "Enter your SSH username under Connection & SSH." }
            if !sshUseKeyAuth && sshPassword.isEmpty { return "Enter your SSH password or switch to Ed25519 Key." }
        }
        return "Ready to connect."
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ControlDesign.section) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? host.displayName : displayName)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(ControlDesign.ink)
                            .accessibilityAddTraits(.isHeader)
                        ControlMono(text: "\(address) · macOS Screen Sharing", size: 9.5)
                    }

                    VStack(alignment: .leading, spacing: ControlDesign.stack) {
                        ControlChoiceRow(
                            key: "Sign-in method",
                            selection: $authMode,
                            options: [(.macAccount, "Mac Account"), (.vncPassword, "VNC Pass"), (.none, "None")]
                        )

                        Text(authHint)
                            .font(.caption)
                            .foregroundStyle(ControlDesign.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if authMode == .macAccount {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Mac short username")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(ControlDesign.secondary)
                                TextField("Mac short username", text: $username, prompt: Text(verbatim: "alex"))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .textContentType(.username)
                                    .focused($focusedField, equals: .username)
                                    .submitLabel(.next)
                                    .onSubmit { focusedField = .password }
                                    .padding(.horizontal, ControlDesign.inset)
                                    .frame(minHeight: ControlDesign.lineHeight)
                                    .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                                            .strokeBorder(ControlDesign.ink.opacity(focusedField == .username ? 0.5 : 0), lineWidth: 1)
                                    }
                            }
                        }

                        if authMode != .none {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(authMode == .macAccount ? "Mac login password" : "VNC password")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(ControlDesign.secondary)
                                HStack(spacing: ControlDesign.gap) {
                                    Group {
                                        if showPassword {
                                            TextField(
                                                authMode == .macAccount ? "Mac login password" : "VNC password",
                                                text: $password
                                            )
                                            .textInputAutocapitalization(.never)
                                            .autocorrectionDisabled()
                                        } else {
                                            SecureField(
                                                authMode == .macAccount ? "Mac login password" : "VNC password",
                                                text: $password
                                            )
                                        }
                                    }
                                    .textContentType(.password)
                                    .focused($focusedField, equals: .password)
                                    .submitLabel(.go)
                                    .onSubmit(submit)

                                    Button {
                                        AppHaptics.selection()
                                        showPassword.toggle()
                                    } label: {
                                        Image(systemName: showPassword ? "eye.slash" : "eye")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(ControlDesign.secondary)
                                            .frame(width: ControlDesign.minTouchTarget, height: ControlDesign.minTouchTarget)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(showPassword ? "Hide password" : "Show password")
                                }
                                .padding(.horizontal, ControlDesign.inset)
                                .frame(minHeight: ControlDesign.lineHeight)
                                .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                                .overlay {
                                    RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                                        .strokeBorder(ControlDesign.ink.opacity(focusedField == .password ? 0.5 : 0), lineWidth: 1)
                                }
                            }

                            Toggle("Save password in Keychain", isOn: $remembersPassword)
                                .toggleStyle(ControlSwitchStyle())
                        }

                        ControlRule()
                        Toggle("View only", isOn: $viewOnly)
                            .toggleStyle(ControlSwitchStyle())

                        if allowsEditingEndpoint {
                            ControlRule()
                            Button {
                                AppHaptics.selection()
                                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                                    showsConnectionOptions.toggle()
                                }
                            } label: {
                                HStack(spacing: ControlDesign.gap) {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(ControlDesign.secondary)
                                    Text(useSSHTunnel ? "Name, Address & SSH Tunnel (active)" : "Name, Address & SSH Tunnel")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(ControlDesign.ink)
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(ControlDesign.secondary)
                                        .rotationEffect(.degrees(showsConnectionOptions ? 90 : 0))
                                }
                                .frame(minHeight: ControlDesign.minTouchTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if showsConnectionOptions {
                                VStack(alignment: .leading, spacing: ControlDesign.stack) {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text("Display name")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(ControlDesign.secondary)
                                        TextField("Display name", text: $displayName, prompt: Text("Studio Mac"))
                                            .focused($focusedField, equals: .displayName)
                                            .submitLabel(.next)
                                            .onSubmit { focusedField = .address }
                                            .padding(.horizontal, ControlDesign.inset)
                                            .frame(minHeight: ControlDesign.lineHeight)
                                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                                    }

                                    VStack(alignment: .leading, spacing: 5) {
                                        Text("Mac address (IP, .local, vnc://, or Tailscale)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(ControlDesign.secondary)
                                        TextField("Mac address", text: $address, prompt: Text(verbatim: "my-mac.local or 100.x.y.z"))
                                            .font(.system(.body, design: .monospaced))
                                            .textInputAutocapitalization(.never)
                                            .autocorrectionDisabled()
                                            .keyboardType(.URL)
                                            .focused($focusedField, equals: .address)
                                            .submitLabel(.done)
                                            .onSubmit { focusedField = nil }
                                            .padding(.horizontal, ControlDesign.inset)
                                            .frame(minHeight: ControlDesign.lineHeight)
                                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                                    }

                                    Toggle("Connect over SSH tunnel", isOn: $useSSHTunnel)
                                        .toggleStyle(ControlSwitchStyle())

                                    if useSSHTunnel {
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text("SSH server host (blank = Mac address)")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(ControlDesign.secondary)
                                            TextField("SSH server host", text: $sshHost, prompt: Text(verbatim: "mac.example.ts.net"))
                                                .font(.system(.body, design: .monospaced))
                                                .textInputAutocapitalization(.never)
                                                .autocorrectionDisabled()
                                                .keyboardType(.URL)
                                                .focused($focusedField, equals: .sshHost)
                                                .submitLabel(.next)
                                                .onSubmit { focusedField = .sshUsername }
                                                .padding(.horizontal, ControlDesign.inset)
                                                .frame(minHeight: ControlDesign.lineHeight)
                                                .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                                        }

                                        let sshRowLayout = dynamicTypeSize.isAccessibilitySize
                                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ControlDesign.stack))
                                            : AnyLayout(HStackLayout(alignment: .top, spacing: ControlDesign.gap))
                                        sshRowLayout {
                                            VStack(alignment: .leading, spacing: 5) {
                                                Text("SSH username")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(ControlDesign.secondary)
                                                TextField("SSH username", text: $sshUsername, prompt: Text(verbatim: username.isEmpty ? "alex" : username))
                                                    .textInputAutocapitalization(.never)
                                                    .autocorrectionDisabled()
                                                    .focused($focusedField, equals: .sshUsername)
                                                    .submitLabel(.next)
                                                    .onSubmit { focusedField = .sshPort }
                                                    .padding(.horizontal, ControlDesign.inset)
                                                    .frame(minHeight: ControlDesign.lineHeight)
                                                    .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                                            }
                                            VStack(alignment: .leading, spacing: 5) {
                                                Text("Port")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(ControlDesign.secondary)
                                                TextField("Port", text: $sshPort, prompt: Text(verbatim: "22"))
                                                    .font(.system(.body, design: .monospaced))
                                                    .keyboardType(.numberPad)
                                                    .focused($focusedField, equals: .sshPort)
                                                    .padding(.horizontal, ControlDesign.stack)
                                                    .frame(minHeight: ControlDesign.lineHeight)
                                                    .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                                            }
                                            .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 88)
                                        }

                                        ControlChoiceRow(
                                            key: "SSH authentication",
                                            selection: $sshUseKeyAuth,
                                            options: [(true, "Ed25519 Key"), (false, "SSH Password")]
                                        )

                                        if sshUseKeyAuth {
                                            Button {
                                                UIPasteboard.general.string = SSHTunnelKeyStore.authorizedKeysLine()
                                                AppHaptics.selection()
                                                copiedSSHKey = true
                                                copiedSSHKeyTask?.cancel()
                                                copiedSSHKeyTask = Task { @MainActor in
                                                    try? await Task.sleep(for: .seconds(2.5))
                                                    guard !Task.isCancelled else { return }
                                                    copiedSSHKey = false
                                                }
                                            } label: {
                                                HStack(spacing: ControlDesign.gap) {
                                                    Image(systemName: copiedSSHKey ? "checkmark.circle.fill" : "key.fill")
                                                        .foregroundStyle(copiedSSHKey ? ControlDesign.available : ControlDesign.ink)
                                                    Text(copiedSSHKey ? "Public Key Copied" : "Copy Vamp Control Public Key")
                                                        .font(.subheadline.weight(.semibold))
                                                    Spacer()
                                                }
                                                .foregroundStyle(ControlDesign.ink)
                                                .padding(.horizontal, ControlDesign.inset)
                                                .frame(minHeight: ControlDesign.lineHeight)
                                                .controlGlass(radius: ControlDesign.innerRadius, interactive: true, emphasis: .control)
                                            }
                                            .buttonStyle(ControlPressStyle())
                                        } else {
                                            HStack(spacing: ControlDesign.gap) {
                                                Group {
                                                    if showSSHPassword {
                                                        TextField("SSH password", text: $sshPassword)
                                                            .textInputAutocapitalization(.never)
                                                            .autocorrectionDisabled()
                                                    } else {
                                                        SecureField("SSH password", text: $sshPassword)
                                                    }
                                                }
                                                .textContentType(.password)
                                                .focused($focusedField, equals: .sshPassword)
                                                .submitLabel(.go)
                                                .onSubmit(submit)

                                                Button {
                                                    showSSHPassword.toggle()
                                                } label: {
                                                    Image(systemName: showSSHPassword ? "eye.slash" : "eye")
                                                        .font(.subheadline)
                                                        .foregroundStyle(ControlDesign.secondary)
                                                        .frame(width: ControlDesign.minTouchTarget, height: ControlDesign.minTouchTarget)
                                                        .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)
                                            }
                                            .padding(.horizontal, ControlDesign.inset)
                                            .frame(minHeight: ControlDesign.lineHeight)
                                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                                        }
                                    }
                                }
                                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                            }
                        }

                        Text("Passwords stay strictly on this device in Apple Keychain and are sent directly to your Mac over your private network.")
                            .font(.footnote)
                            .foregroundStyle(ControlDesign.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(ControlDesign.inset)
                    .controlGlass()
                }
                .frame(maxWidth: ControlDesign.readableWidth, alignment: .leading)
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, ControlDesign.gap)
                .padding(.bottom, ControlDesign.section)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background { ControlBackground() }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if focusedField == nil {
                    VStack(spacing: ControlDesign.gap) {
                        ControlPrimaryButton(
                            title: onSaveOnly != nil ? "Save & Connect" : "Connect",
                            symbol: "arrow.right",
                            isDisabled: !canSubmit,
                            fillsWidth: false,
                            action: submit
                        )
                        if !canSubmit {
                            Text(missingPrompt)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(ControlDesign.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, ControlDesign.gutter)
                        }
                    }
                    .padding(.vertical, ControlDesign.stack)
                    .frame(maxWidth: .infinity)
                    .background { ControlEdgeFade(edge: .bottom) }
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: focusedField == nil)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                if let onSaveOnly {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", systemImage: "checkmark") {
                            guard let built = buildUpdatedHost() else { return }
                            saveSSHSecretIfNeeded(for: built.id)
                            onSaveOnly(built, authMode == .none ? "" : password)
                            dismiss()
                        }
                        .disabled(!canSubmit)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    if canSubmit {
                        Button("Connect", action: submit).fontWeight(.semibold)
                    } else {
                        Button("Done") { focusedField = nil }
                    }
                }
            }
        }
        .tint(ControlDesign.accent)
        .onAppear {
            focusedField = (authMode == .macAccount && username.isEmpty) ? .username : (authMode == .none ? nil : .password)
        }
        .onDisappear { copiedSSHKeyTask?.cancel() }
    }

    private func buildUpdatedHost() -> SavedScreenSharingHost? {
        guard let parsed = SavedScreenSharingHost.parseAddress(address) else { return nil }
        var updated = host
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.displayName = trimmedName.isEmpty ? parsed.hostname : trimmedName
        if parsed.hostname != host.hostname || parsed.port != host.port {
            updated.hostname = parsed.hostname
            updated.port = parsed.port
            updated.bonjourServiceName = nil
        }
        updated.authMode = authMode
        updated.username = authMode == .macAccount ? username.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        updated.remembersPassword = authMode == .none ? false : remembersPassword
        updated.viewOnly = viewOnly
        if useSSHTunnel {
            let rawSSH = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedSSHHost: String
            if rawSSH.isEmpty {
                resolvedSSHHost = parsed.hostname
            } else if let parsedSSH = SavedScreenSharingHost.parseAddress(rawSSH) {
                resolvedSSHHost = parsedSSH.hostname
            } else {
                return nil
            }
            let effectivePort = parsedSSHPort ?? 22
            updated.sshTunnel = SSHTunnelConfiguration(
                enabled: true,
                sshHost: resolvedSSHHost,
                sshPort: effectivePort,
                sshUsername: effectiveSSHUsername,
                usePublicKeyAuth: sshUseKeyAuth,
                remoteTargetHost: "127.0.0.1",
                remoteTargetPort: parsed.port
            )
        } else {
            updated.sshTunnel = nil
        }
        return updated
    }

    private func saveSSHSecretIfNeeded(for hostID: UUID) {
        if useSSHTunnel && !sshUseKeyAuth && !sshPassword.isEmpty {
            SSHTunnelKeyStore.saveSSHPassword(sshPassword, for: hostID)
        } else if !useSSHTunnel || sshUseKeyAuth {
            SSHTunnelKeyStore.deleteSSHPassword(for: hostID)
        }
    }

    private func submit() {
        guard canSubmit, let updated = buildUpdatedHost() else { return }
        saveSSHSecretIfNeeded(for: updated.id)
        onConnect(updated, authMode == .none ? "" : password)
    }
}
#endif
