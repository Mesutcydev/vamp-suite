import Combine
import Foundation
import os
import SharedModels
import SharedProtocol
import TransportWebRTC

private let appStreamLog = Logger(subsystem: "com.mesutcy.remotedesktop.stream", category: "AppStream")

enum AppStreamApplicationProfile {
    private static let terminalBundleIDs: Set<String> = [
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "com.github.wez.wezterm",
        "com.github.wez.wezterm-gui",
        "dev.warp.warp",
        "dev.warp.warp-stable",
        "io.alacritty",
        "net.kovidgoyal.kitty",
        "co.zeit.hyper",
    ]

    static func isTerminal(bundleIdentifier: String?, name: String) -> Bool {
        if let bundleIdentifier,
           terminalBundleIDs.contains(bundleIdentifier.lowercased()) {
            return true
        }
        let normalized = name.lowercased()
        return ["terminal", "iterm", "ghostty", "wezterm", "warp", "alacritty", "kitty", "hyper"]
            .contains { normalized.contains($0) }
    }

}

/// Tracks the latest explicit sizing intent independently of the in-flight transport request.
struct AppStreamSizingIntent {
    private(set) var generation: UUID?
    private(set) var pending = false

    @discardableResult mutating func request() -> UUID {
        let token = UUID()
        generation = token
        pending = true
        return token
    }

    mutating func markSent(_ token: UUID) {
        if accepts(token) { pending = false }
    }

    mutating func cancel() {
        generation = nil
        pending = false
    }

    func accepts(_ token: UUID) -> Bool { generation == token }
}

/// Client-side driver for App Streaming. Self-contained: it consumes the broadcast
/// `receiveDataMessages()` stream directly (like `ClientFileTransferManager`), so it needs no
/// changes to `ClientSessionCoordinator`'s dispatch. It sends `applicationList` /
/// `streamTargetSwitch` requests (auto-authenticated by `sendDataMessage`) and turns the host's
/// results — including the unsolicited target-lost result — into an explicit UI state machine.
@MainActor
final class AppStreamViewModel: ObservableObject {

    /// Explicit session state (no conflicting booleans). `.streaming` means the host confirmed
    /// the target; the view treats it as *interactive* once `sessionCoordinator.phase == .receiving`
    /// (a real first frame), which avoids a "connected but frozen" surface.
    enum Status: Equatable {
        case idle
        case loadingApps
        case browsing
        case launching(name: String)
        case streaming(target: StreamTarget, name: String)
        case failed(reason: String)
        case targetLost(reason: String)
    }

    /// The currently-streamed window's geometry (point size + Retina scale), used to map touch
    /// input into the window. Nil unless a window is streaming.
    struct StreamedWindow: Equatable {
        let windowID: String
        let pointWidth: Double
        let pointHeight: Double
        let scale: Double
    }

    @Published private(set) var applications: [RemoteApplication] = []
    @Published private(set) var status: Status = .idle
    @Published private(set) var streamedWindow: StreamedWindow?
    @Published private(set) var streamedApplication: RemoteApplication?
    /// The app picked before connecting; opens as soon as the Mac's list arrives.
    var launchWhenListed: String?

    @Published private(set) var isGeometryChanging = false
    @Published private(set) var isResizing = false
    @Published private(set) var geometryRevision = 0
    @Published private(set) var sizingNotice: String?
    @Published private(set) var supportsAdaptiveSizing = false
    @Published private(set) var sizingMode: AppWindowSizingMode = .adaptive
    private var viewportSize = CGSize.zero
    private var sizingIntent = AppStreamSizingIntent()
    private var resizeTask: Task<Void, Never>?
    private var targetSendTask: Task<Void, Never>?
    private var videoRecoveryTask: Task<Void, Never>?
    private var lastControlRequestAt: TimeInterval?
    private var isSuspended = false
    private var lastRequestedViewport = CGSize.zero
    /// Window whose viewport-shape assertion has already been sent. Reset whenever the user picks
    /// a new target, so each window gets at most one "match my phone's shape" follow-up.
    private var viewportAspectAssertedWindowID: String?
    private var resumeSelection: (RemoteApplication, String, String)?
    private var selectionFingerprint: String?

    private let environment: ClientAppEnvironment
    private var receiveTask: Task<Void, Never>?
    private var listRetryTask: Task<Void, Never>?
    private var launchTimeoutTask: Task<Void, Never>?
    private var pendingTargetName: String?
    private var pendingRequestID: UUID?
    private var pendingCloseRequestID: UUID?
    private var pendingCloseName: String?
    private var closeTimeoutTask: Task<Void, Never>?
    private var clientViewportAspect: Double?
    private var listOffset = 0
    private var loadingApplications: [RemoteApplication] = []

    /// An older host may omit icons to keep a refresh below the control-channel limit. Keep
    /// artwork already received in this session for the same bundle identifier.
    static func preservingIcons(
        in incoming: [RemoteApplication],
        from previous: [RemoteApplication]
    ) -> [RemoteApplication] {
        let known = previous.reduce(into: [String: String]()) { icons, app in
            if let encoded = app.iconPNGBase64, !encoded.isEmpty { icons[app.id] = encoded }
        }
        return incoming.map { app in
            var result = app
            if result.iconPNGBase64?.isEmpty ?? true { result.iconPNGBase64 = known[app.id] }
            return result
        }
    }

    init(environment: ClientAppEnvironment) {
        self.environment = environment
    }

    /// True when the connected host negotiated App Streaming (macOS 14+ host).
    var isSupported: Bool {
        environment.sessionCoordinator.negotiatedCapabilities?.supportsAppStreaming ?? false
    }

    /// Begin consuming host messages. Safe to call repeatedly.
    ///
    /// The stream is created (which registers our broadcast continuation) *synchronously* here,
    /// before `requestApplicationList()` runs — otherwise the request could be sent before the
    /// receive loop is registered and the host's snapshot would be missed (the "stuck on
    /// Loading applications" race).
    /// Optional hook notified when interaction eligibility changes (e.g. after resume/unlock
    /// or view-only mode changes) so input controllers stay synchronized with `canInteract`.
    var onInteractionEligibilityChanged: ((Bool) -> Void)?

    /// True when the streamed window is active, unlocked, not suspended, and the session permits input.
    var canInteract: Bool {
        guard !isSuspended,
              case .streaming = status,
              streamedWindow != nil,
              environment.sessionCoordinator.sessionMode != .viewOnly,
              environment.sessionCoordinator.hostLockState == .unlockedActiveSession else {
            return false
        }
        return true
    }

    private func notifyInteractionEligibility() {
        onInteractionEligibilityChanged?(canInteract)
    }

    func start() {
        isSuspended = false
        notifyInteractionEligibility()
        guard receiveTask == nil else { return }
        let stream = environment.webRTCSessionManager.receiveDataMessages()
        receiveTask = Task { [weak self] in
            for await envelope in stream {
                if Task.isCancelled { break }
                self?.handle(envelope)
            }
            if let self, !Task.isCancelled {
                self.receiveTask = nil
            }
        }
    }

    func stop() {
        // Explicit user disconnect clears `lastEndpoint`; drop any resume selection so a
        // later fresh connection starts cleanly in the app browser.
        if environment.sessionCoordinator.lastEndpoint == nil {
            forgetSelection()
        } else if let app = streamedApplication, let window = streamedWindow, let fingerprint = selectionFingerprint {
            resumeSelection = (app, window.windowID, fingerprint)
        }
        resizeTask?.cancel()
        resizeTask = nil
        targetSendTask?.cancel()
        targetSendTask = nil
        isResizing = false
        isGeometryChanging = false
        receiveTask?.cancel()
        receiveTask = nil
        listRetryTask?.cancel()
        listRetryTask = nil
        launchTimeoutTask?.cancel()
        launchTimeoutTask = nil
        closeTimeoutTask?.cancel()
        closeTimeoutTask = nil
        videoRecoveryTask?.cancel()
        videoRecoveryTask = nil
        applications = []
        launchWhenListed = nil
        streamedWindow = nil
        streamedApplication = nil
        pendingTargetName = nil
        pendingRequestID = nil
        pendingCloseRequestID = nil
        pendingCloseName = nil
        supportsAdaptiveSizing = false
        status = .idle
        notifyInteractionEligibility()
    }

    /// Tears down App Stream state on an explicit user disconnect, ensuring no stale
    /// window selection survives into a future session.
    func handleExplicitDisconnect() {
        forgetSelection()
        stop()
    }

    // MARK: - Intents

    /// Measured viewport validity and change significance.
    ///
    /// Pure so the portrait-ordering and coalescing rules are unit-testable. This is the single
    /// gate between SwiftUI layout and the host resize request: it must reject invalid/zero/
    /// non-finite sizes (an early layout pass reports `.zero`), keep the width/height ordering the
    /// container actually has — a portrait measurement must never become a landscape request —
    /// and coalesce sub-2pt layout noise so control overlays and keyboard animations cannot drive
    /// a window-resize loop on the Mac.
    static func measuredViewport(
        size: CGSize,
        previous: CGSize
    ) -> (aspect: Double, size: CGSize)? {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        let aspect = Double(size.width / size.height)
        guard aspect.isFinite, (0.25...4).contains(aspect) else { return nil }
        guard abs(size.width - previous.width) > 2
                || abs(size.height - previous.height) > 2 else { return nil }
        return (aspect, size)
    }

    func updateClientViewport(size: CGSize) {
        guard let measured = Self.measuredViewport(size: size, previous: viewportSize) else { return }
        clientViewportAspect = measured.aspect
        viewportSize = measured.size
        scheduleResize()
    }

    func setSizingMode(_ mode: AppWindowSizingMode) {
        guard supportsAdaptiveSizing else {
            sizingNotice = "Update Vamp Sync to enable adaptive sizing and Original Size."
            return
        }
        sizingMode = mode
        sizingIntent.request()
        lastRequestedViewport = .zero
        scheduleResize(force: true)
    }

    private func scheduleResize(force: Bool = false) {
        guard force || sizingMode == .adaptive || sizingIntent.pending else { return }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, !self.isResizing, !self.isSuspended, self.supportsAdaptiveSizing,
                  case .streaming = self.status, let window = self.streamedWindow,
                  let app = self.streamedApplication,
                  (self.sizingIntent.pending || self.lastRequestedViewport != self.viewportSize),
                  self.environment.sessionCoordinator.hostLockState == .unlockedActiveSession else { return }
            self.isResizing = true
            self.sendTargetRequest(app, windowID: window.windowID)
        }
    }

    func forgetSelection() { resumeSelection = nil; selectionFingerprint = nil }

    /// An app window was open when the connection dropped; the next app list reopens it.
    var hasPendingResume: Bool { resumeSelection != nil }

    /// Re-selects the currently streamed app/window so the host rebuilds its capture
    /// pipeline. Used by escalating video recovery when a keyframe request alone does
    /// not restart frame flow (e.g. after a host restart killed the encoder).
    func retryCurrentTarget() {
        guard let application = streamedApplication else { return }
        sendTargetRequest(application, windowID: streamedWindow?.windowID)
    }

    /// Escalating recovery for a stalled video channel. A single keyframe request cannot
    /// revive a dead host pipeline — it would leave the user staring at an eternal
    /// "Opening…" spinner with only a Recovery bar that never works. This walks up the
    /// repair ladder: keyframe → full target re-switch (host rebuilds capture + encode)
    /// → an explicit failure state the user can act on. `isStalled` reports whether no
    /// frame has decoded since recovery began.
    func recoverVideo(isStalled: @escaping () -> Bool) {
        environment.sessionCoordinator.requestKeyframeRefresh(reason: "Video recovery: keyframe")
        videoRecoveryTask?.cancel()
        videoRecoveryTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, isStalled() else { return }
            self.retryCurrentTarget()
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, isStalled() else { return }
            if case .streaming = self.status {
                self.status = .targetLost(reason: "Video could not be recovered. Reopen the app from the app list.")
            }
        }
    }

    func cancelVideoRecovery() {
        videoRecoveryTask?.cancel()
        videoRecoveryTask = nil
    }

    func suspendInteraction() {
        pauseForHostLock()
    }


    /// The start of the Mac's app list, where its running apps are, without opening the browser.
    /// Ends with the session or after a bounded timeout when the Mac does not answer.
    func runningApplications(atLeast count: Int) async -> [RemoteApplication] {
        let coordinator = environment.sessionCoordinator
        guard coordinator.hostLockState == .unlockedActiveSession, let sessionID = coordinator.activeSessionID else { return [] }
        let messages = environment.webRTCSessionManager.receiveDataMessages()
        let senderDeviceID = environment.clientIdentity.id
        func request(_ offset: Int) {
            try? Self.sendApplicationListRequest(
                ApplicationListRequestMessage(sessionID: sessionID, senderDeviceID: senderDeviceID, offset: offset),
                sessionTokenHex: coordinator.currentSessionTokenHex, over: environment.webRTCSessionManager)
        }
        var found: [RemoteApplication] = []
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                var offset = 0
                request(offset)
                for await envelope in messages {
                    guard !Task.isCancelled else { break }
                    guard envelope.kind == .applicationList && self.isEnvelopeAuthenticated(envelope) else { continue }
                    guard let page = try? envelope.decodeApplicationListSnapshot(), page.sessionID == sessionID,
                          page.senderDeviceID == senderDeviceID, (page.offset ?? 0) == offset else { continue }
                    found += page.applications
                    guard found.count < count, let next = page.nextOffset, next > offset else { break }
                    offset = next
                    request(offset)
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(8))
            }
            _ = await group.next()
            group.cancelAll()
        }
        return found
    }

    func requestApplicationList() {
        guard environment.sessionCoordinator.hostLockState == .unlockedActiveSession else {
            listRetryTask?.cancel()
            listRetryTask = nil
            status = .browsing
            return
        }
        guard environment.sessionCoordinator.activeSessionID != nil else {
            status = .failed(reason: "Not connected to a Mac.")
            return
        }
        listOffset = 0
        loadingApplications = []
        status = .loadingApps
        sendListRequest(attempt: 1)
    }

    /// Older hosts can miss the initial control-auth packet during startup. Repeat the
    /// idempotent handshake before each bounded inventory attempt so they can recover.
    private func sendListRequest(attempt: Int) {
        guard let sessionID = environment.sessionCoordinator.activeSessionID else {
            status = .failed(reason: "Not connected to a Mac.")
            return
        }
        let request = ApplicationListRequestMessage(
            sessionID: sessionID,
            senderDeviceID: environment.clientIdentity.id,
            offset: listOffset
        )
        do {
            try Self.sendApplicationListRequest(
                request,
                sessionTokenHex: environment.sessionCoordinator.currentSessionTokenHex,
                over: environment.webRTCSessionManager
            )
            appStreamLog.info("requestApplicationList sent attempt=\(attempt, privacy: .public) session=\(sessionID.uuidString, privacy: .public)")
        } catch {
            appStreamLog.error("requestApplicationList send failed: \(String(describing: error), privacy: .public)")
        }

        listRetryTask?.cancel()
        listRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            // Still waiting? Retry (up to a bound) or surface a failure.
            // Cached apps remain visible during refresh; only a new snapshot ends the wait.
            guard case .loadingApps = self.status else { return }
            if attempt < 6 {
                self.sendListRequest(attempt: attempt + 1)
            } else {
                self.status = .failed(reason: "The Mac didn't send its apps. Tap Retry.")
            }
        }
    }

    static func sendApplicationListRequest(
        _ request: ApplicationListRequestMessage,
        sessionTokenHex: String?,
        over transport: any WebRTCSessionManaging
    ) throws {
        if let sessionTokenHex {
            try transport.sendDataMessage(try DataChannelEnvelope.controlAuth(
                ControlChannelAuthMessage(sessionID: request.sessionID, sessionToken: sessionTokenHex)
            ))
        }
        try transport.sendDataMessage(try DataChannelEnvelope.applicationListRequest(request))
    }

    func close(_ application: RemoteApplication) {
        // App Store edition is View Only: closing a host app is a remote change.
        #if VAMP_APP_STORE
        status = .failed(reason: "Closing apps is not available in the App Store edition.")
        return
        #endif
        guard ApplicationClosePolicy.canClose(application.bundleIdentifier) else {
            status = .failed(reason: "\(application.name) cannot be closed remotely.")
            return
        }
        guard environment.sessionCoordinator.hostLockState == .unlockedActiveSession else {
            status = .failed(reason: "Unlock the Mac to close applications.")
            return
        }
        guard let sessionID = environment.sessionCoordinator.activeSessionID else {
            status = .failed(reason: "Not connected to a Mac.")
            return
        }
        lastControlRequestAt = ProcessInfo.processInfo.systemUptime
        pendingCloseName = application.name
        pendingCloseRequestID = UUID()
        let request = ApplicationCloseRequestMessage(
            sessionID: sessionID,
            bundleIdentifier: application.bundleIdentifier,
            senderDeviceID: environment.clientIdentity.id,
            requestID: pendingCloseRequestID
        )
        do {
            try environment.webRTCSessionManager.sendDataMessage(
                try DataChannelEnvelope.applicationCloseRequest(request))
        } catch {
            status = .failed(reason: "Could not ask the Mac to close \(application.name).")
            pendingCloseRequestID = nil
            pendingCloseName = nil
            return
        }
        armCloseTimeout(name: application.name)
    }

    func select(_ application: RemoteApplication, windowID: String? = nil) {
        guard environment.sessionCoordinator.hostLockState == .unlockedActiveSession else {
            status = .failed(reason: "Unlock the Mac to open applications.")
            return
        }
        guard environment.sessionCoordinator.activeSessionID != nil else {
            status = .failed(reason: "Not connected to a Mac.")
            return
        }
        resumeSelection = nil
        selectionFingerprint = environment.sessionCoordinator.connectedHostFingerprint
        sizingIntent.cancel()
        viewportAspectAssertedWindowID = nil
        streamedApplication = application
        sendTargetRequest(application, windowID: windowID)
    }

    private func sendTargetRequest(_ application: RemoteApplication, windowID: String?) {
        if !isResizing { status = .launching(name: application.name) }
        targetSendTask?.cancel()
        let sessionID = environment.sessionCoordinator.activeSessionID
        targetSendTask = Task { [weak self] in
            guard let self else { return }
            let delay = Self.controlRequestDelay(last: self.lastControlRequestAt, now: ProcessInfo.processInfo.systemUptime)
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, !self.isSuspended,
                  sessionID == self.environment.sessionCoordinator.activeSessionID else {
                self.isResizing = false
                return
            }
            self.performTargetRequest(application, windowID: windowID)
        }
    }

    /// The host shares a two-second limiter across close and target-switch commands.
    /// Debounce layout at 300ms, but wait out that limiter instead of losing a request.
    static func controlRequestDelay(last: TimeInterval?, now: TimeInterval) -> TimeInterval {
        guard let last else { return 0 }
        return max(0, 2.1 - (now - last))
    }

    /// The sizing fields that go on the wire, derived from the measured viewport.
    ///
    /// Pure so the portrait/landscape ordering and the "don't resize a legacy host" rule are
    /// unit-testable. Width and height are emitted in the order the container actually measured
    /// them — they are never sorted or min/max'd, so a portrait viewport cannot arrive at the
    /// host as a landscape aspect. The legacy `clientViewportAspect` hint is sent only once the
    /// host has acknowledged sizing support, so an older Sync that lacks the metadata keeps the
    /// window at its original size instead of performing the old narrow-window resize.
    static func sizingRequestFields(
        viewport: CGSize,
        aspect: Double?,
        mode: AppWindowSizingMode,
        hostAcknowledgedSizing: Bool
    ) -> (aspect: Double?, width: Double?, height: Double?) {
        let width = viewport.width > 0 && viewport.width.isFinite ? Double(viewport.width) : nil
        let height = viewport.height > 0 && viewport.height.isFinite ? Double(viewport.height) : nil
        let sendAspect = hostAcknowledgedSizing && mode == .adaptive ? aspect : nil
        return (sendAspect, width, height)
    }

    /// Whether the window the Mac accepted still disagrees with this device's viewport shape.
    ///
    /// A stream can start before the surface reports its size — a resumed selection, or a switch
    /// issued while the browser was still on screen — and the host then keeps the window at its
    /// original landscape shape, which the phone renders letterboxed. Once the host has proven it
    /// supports adaptive sizing, the client asserts the measured shape a single time per window;
    /// the flag keeps a Mac that legitimately cannot take that shape from ping-ponging switches.
    static func needsViewportAspectAssertion(
        appliedWidth: Double,
        appliedHeight: Double,
        desiredAspect: Double?,
        supportsAdaptiveSizing: Bool,
        mode: AppWindowSizingMode,
        alreadyAsserted: Bool
    ) -> Bool {
        guard supportsAdaptiveSizing, mode == .adaptive, !alreadyAsserted else { return false }
        return windowShapeMismatch(
            appliedWidth: appliedWidth, appliedHeight: appliedHeight, desiredAspect: desiredAspect)
    }

    /// The single definition of "the Mac kept a different shape": the accepted window's aspect
    /// differs from the requested one by more than 5%. The host applies the same tolerance to the
    /// notice it sends, and the client uses this to offer Fill Screen — so the message and the
    /// remedy can never disagree.
    static func windowShapeMismatch(
        appliedWidth: Double,
        appliedHeight: Double,
        desiredAspect: Double?
    ) -> Bool {
        guard let desiredAspect, desiredAspect.isFinite, desiredAspect > 0,
              appliedWidth > 0, appliedHeight > 0,
              appliedWidth.isFinite, appliedHeight.isFinite
        else { return false }
        return abs(appliedWidth / appliedHeight - desiredAspect) > 0.05
    }

    private func performTargetRequest(_ application: RemoteApplication, windowID: String?) {
        guard let sessionID = environment.sessionCoordinator.activeSessionID else {
            isResizing = false
            status = .failed(reason: "Not connected to a Mac.")
            notifyInteractionEligibility()
            return
        }
        lastControlRequestAt = ProcessInfo.processInfo.systemUptime
        pendingTargetName = application.name
        pendingRequestID = UUID()
        if !isResizing { status = .launching(name: application.name) }
        lastRequestedViewport = viewportSize
        if let token = sizingIntent.generation { sizingIntent.markSent(token) }
        armLaunchTimeout(name: application.name)
        let sizing = Self.sizingRequestFields(
            viewport: viewportSize,
            aspect: clientViewportAspect,
            mode: sizingMode,
            hostAcknowledgedSizing: supportsAdaptiveSizing)
        let request = StreamTargetSwitchRequestMessage(
            sessionID: sessionID,
            target: windowID.map(StreamTarget.window) ?? .application(application.bundleIdentifier),
            senderDeviceID: environment.clientIdentity.id,
            clientViewportAspect: sizing.aspect,
            viewportWidth: sizing.width,
            viewportHeight: sizing.height,
            sizingMode: sizingMode,
            requestID: pendingRequestID
        )
        do {
            try environment.webRTCSessionManager.sendDataMessage(
                try DataChannelEnvelope.streamTargetSwitch(request))
        } catch {
            isResizing = false
            pendingRequestID = nil
            launchTimeoutTask?.cancel()
            status = .failed(reason: "Could not start \(application.name).")
        }
    }

    /// Safety net for a host that dies mid-launch. It must outlast the host's own bounded
    /// launch loop (up to ~20s of window polling on a cold start) or a slow app reports a
    /// failure here while the Mac is still opening it.
    private func armLaunchTimeout(name: String) {
        launchTimeoutTask?.cancel()
        launchTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if !self.isResizing { guard case .launching = self.status else { return } }
            self.isResizing = false
            self.pendingRequestID = nil
            self.pendingTargetName = nil
            self.status = .failed(reason: "The Mac did not open \(name) in time. Tap Retry.")
        }
    }

    private func armCloseTimeout(name: String) {
        closeTimeoutTask?.cancel()
        closeTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled else { return }
            guard self.pendingCloseRequestID != nil else { return }
            self.pendingCloseRequestID = nil
            self.pendingCloseName = nil
            self.status = .failed(reason: "The Mac did not close \(name) in time.")
        }
    }

    func backToApps() {
        sizingIntent.cancel()
        targetSendTask?.cancel()
        targetSendTask = nil
        cancelVideoRecovery()
        forgetSelection()
        resizeTask?.cancel()
        resizeTask = nil
        isResizing = false
        launchTimeoutTask?.cancel()
        launchTimeoutTask = nil
        pendingTargetName = nil
        pendingRequestID = nil
        streamedWindow = nil
        streamedApplication = nil
        viewportAspectAssertedWindowID = nil
        status = .browsing
        notifyInteractionEligibility()
        requestApplicationList()
    }

    /// A locked Mac intentionally rejects app inventory and launch commands. Pause bounded
    /// retries while locked, then let the view resume them immediately after the host reports
    /// an unlocked session. An already-running stream keeps its target state for fast recovery.
    func pauseForHostLock() {
        isSuspended = true
        isGeometryChanging = false
        targetSendTask?.cancel()
        resizeTask?.cancel()
        isResizing = false
        pendingRequestID = nil
        listRetryTask?.cancel()
        listRetryTask = nil
        launchTimeoutTask?.cancel()
        launchTimeoutTask = nil
        if case .streaming = status {
            notifyInteractionEligibility()
            return
        }
        pendingTargetName = nil
        pendingRequestID = nil
        status = .browsing
        notifyInteractionEligibility()
    }

    func resumeAfterHostUnlock() {
        isSuspended = false
        notifyInteractionEligibility()
        if case .streaming = status {
            lastRequestedViewport = .zero
            scheduleResize()
            return
        }
        requestApplicationList()
    }

    // MARK: - Inbound

    private func isEnvelopeAuthenticated(_ envelope: DataChannelEnvelope) -> Bool {
        guard envelope.kind.requiresControlChannelAuthentication else { return true }
        if environment.webRTCSessionManager.isControlChannelAuthActive {
            return true
        }
        if let token = environment.sessionCoordinator.currentSessionTokenHex {
            return envelope.hasAcceptableTimestamp
                && envelope.hasValidAuthentication(sessionTokenHex: token, expectedDirection: .hostToClient)
        }
        return false
    }

    func handle(_ envelope: DataChannelEnvelope) {
        appStreamLog.debug("rx kind=\(envelope.kind.rawValue, privacy: .public) payload=\(envelope.payload.count, privacy: .public)B")
        guard isEnvelopeAuthenticated(envelope) else {
            appStreamLog.warning("Dropped unauthenticated AppStream envelope kind=\(envelope.kind.rawValue, privacy: .public)")
            return
        }
        switch envelope.kind {
        case .applicationList:
            guard let snapshot = try? envelope.decodeApplicationListSnapshot() else {
                appStreamLog.error("applicationList decode FAILED payload=\(envelope.payload.count, privacy: .public)B")
                return
            }
            guard snapshot.sessionID == environment.sessionCoordinator.activeSessionID,
                  snapshot.senderDeviceID == environment.clientIdentity.id else { return }
            appStreamLog.info("applicationList snapshot apps=\(snapshot.applications.count, privacy: .public)")
            if case .loadingApps = status {
                guard (snapshot.offset ?? 0) == listOffset else { return }
                listRetryTask?.cancel()
                loadingApplications.append(contentsOf: snapshot.applications)
                if let next = snapshot.nextOffset {
                    guard next > listOffset, next <= 65_536,
                          loadingApplications.count <= 65_536 else {
                        status = .failed(reason: "The Mac returned an invalid app list page.")
                        return
                    }
                    listOffset = next
                    sendListRequest(attempt: 1)
                    return
                }
                var seen = Set<String>()
                let unique = loadingApplications.filter { seen.insert($0.id).inserted }
                applications = Self.preservingIcons(in: unique, from: applications)
                loadingApplications = []
                status = .browsing
                if let id = launchWhenListed {
                    launchWhenListed = nil
                    resumeSelection = nil
                    if let application = applications.first(where: { $0.id == id }) { select(application) }
                } else if let (app, windowID, fingerprint) = resumeSelection {
                    resumeSelection = nil
                    if let resolved = Self.resolveResumeTarget(
                        applicationID: app.id,
                        windowID: windowID,
                        expectedFingerprint: fingerprint,
                        connectedFingerprint: environment.sessionCoordinator.connectedHostFingerprint,
                        applications: applications
                    ) {
                        select(resolved.application, windowID: resolved.windowID)
                    }
                }
            }
        case .streamTargetSwitch:
            guard let result = try? envelope.decodeStreamTargetSwitchResult() else { return }
            guard result.sessionID == environment.sessionCoordinator.activeSessionID,
                  result.senderDeviceID == environment.clientIdentity.id else { return }
            apply(result)
        case .applicationClose:
            guard let result = try? envelope.decodeApplicationCloseResult() else { return }
            guard result.sessionID == environment.sessionCoordinator.activeSessionID,
                  result.senderDeviceID == environment.clientIdentity.id else { return }
            applyClose(result)
        default:
            break
        }
    }

    func apply(_ result: StreamTargetSwitchResultMessage) {
        // Returning to the browser cancels the local launch intent. A delayed host reply
        // must not navigate back into a stream the user has already left.
        switch status {
        case .launching, .streaming: break
        default: return
        }
        guard Self.accepts(result, status: status, pendingRequestID: pendingRequestID, isResizing: isResizing) else { return }
        if result.requestID == nil, result.status == .accepted {
            isGeometryChanging = true
            return
        }
        if isResizing, result.status == .accepted { return }
        isGeometryChanging = false
        if isResizing, result.status == .failed || result.status == .rejected {
            isResizing = false
            pendingRequestID = nil
            launchTimeoutTask?.cancel()
            // A failed retarget may have stopped capture. Require explicit recovery.
            streamedWindow = nil
            status = .targetLost(reason: result.reason ?? "Window resize failed. Reopen the app.")
            return
        }

        if result.status == .completed {
            guard let width = result.width, let height = result.height, width > 0, height > 0,
                  let scale = result.scaleFactor,
                  scale.isFinite, scale > 0 else {
                isResizing = false
                pendingRequestID = nil
                launchTimeoutTask?.cancel()
                launchTimeoutTask = nil
                streamedWindow = nil
                status = .failed(reason: "The Mac returned an invalid window size.")
                notifyInteractionEligibility()
                return
            }
            guard result.resolvedTarget.kind == .window else {
                isResizing = false
                return
            }
            isResizing = false
            supportsAdaptiveSizing = result.appliedSizingMode != nil && environment.sessionCoordinator.sessionMode != .viewOnly
            sizingNotice = result.reason
            geometryRevision &+= 1
            streamedWindow = StreamedWindow(
                windowID: result.resolvedTarget.identifier,
                pointWidth: Double(width),
                pointHeight: Double(height),
                scale: scale
            )
            // The Mac applied its own shape (a stream that began before this surface was
            // measured, or a window the Mac could not resize yet). Assert the phone's shape once
            // per window so a portrait device never keeps a letterboxed landscape window.
            let desiredAspect = clientViewportAspect
                ?? (viewportSize.height > 0
                    ? Double(viewportSize.width / viewportSize.height) : nil)
            if Self.needsViewportAspectAssertion(
                appliedWidth: Double(width),
                appliedHeight: Double(height),
                desiredAspect: desiredAspect,
                supportsAdaptiveSizing: supportsAdaptiveSizing,
                mode: sizingMode,
                alreadyAsserted: viewportAspectAssertedWindowID == result.resolvedTarget.identifier) {
                viewportAspectAssertedWindowID = result.resolvedTarget.identifier
                lastRequestedViewport = .zero
            }
        } else if result.status == .failed || result.status == .rejected {
            isResizing = false
            streamedWindow = nil
        }
        status = Self.reduce(status: status, result: result, pendingName: pendingTargetName ?? "Application")
        notifyInteractionEligibility()
        if result.status != .accepted { pendingRequestID = nil }
        if result.status == .completed { scheduleResize() }
        // `.accepted` only means the host took the request; it still has to launch the app and
        // resolve a window. Re-arm rather than leaving the browser stuck on "Opening…" forever.
        if case .launching(let name) = status {
            armLaunchTimeout(name: name)
        } else {
            launchTimeoutTask?.cancel()
            launchTimeoutTask = nil
        }
    }

    static func canResume(applicationID: String, windowID: String, expectedFingerprint: String,
                          connectedFingerprint: String?, applications: [RemoteApplication]) -> Bool {
        !expectedFingerprint.isEmpty && expectedFingerprint == connectedFingerprint
            && applications.contains { $0.id == applicationID && $0.windowIDs.contains(windowID) }
    }

    /// Resolves the best resume target on the same host: prefers the exact prior window ID,
    /// and falls back to targeting the application by bundle identifier (`windowID: nil`)
    /// when the host restarted and assigned new CGWindowIDs.
    static func resolveResumeTarget(
        applicationID: String,
        windowID: String,
        expectedFingerprint: String,
        connectedFingerprint: String?,
        applications: [RemoteApplication]
    ) -> (application: RemoteApplication, windowID: String?)? {
        guard !expectedFingerprint.isEmpty,
              expectedFingerprint == connectedFingerprint,
              let matched = applications.first(where: { $0.id == applicationID }) else {
            return nil
        }
        if matched.windowIDs.contains(windowID) {
            return (matched, windowID)
        }
        return (matched, nil)
    }

    static func accepts(_ result: StreamTargetSwitchResultMessage, status: Status,
                        pendingRequestID: UUID?, isResizing: Bool) -> Bool {
        switch status { case .launching, .streaming: break; default: return false }
        if let requestID = result.requestID { return requestID == pendingRequestID }
        guard !isResizing, case .streaming(let target, _) = status else { return false }
        return result.resolvedTarget == target
    }

    func applyClose(_ result: ApplicationCloseResultMessage) {
        if let requestID = result.requestID {
            guard requestID == pendingCloseRequestID else { return }
        }
        closeTimeoutTask?.cancel()
        closeTimeoutTask = nil
        let name = pendingCloseName ?? result.bundleIdentifier
        pendingCloseRequestID = nil
        pendingCloseName = nil

        switch result.status {
        case .completed, .accepted:
            markClosed(result.bundleIdentifier)
            if streamedApplication?.bundleIdentifier == result.bundleIdentifier {
                backToApps()
            } else if case .streaming = status {
                break
            } else {
                status = .browsing
            }
        case .rejected, .failed:
            status = .failed(reason: result.reason ?? "Could not close \(name).")
        }
    }

    private func markClosed(_ bundleIdentifier: String) {
        applications = applications.map { application in
            guard application.bundleIdentifier == bundleIdentifier else { return application }
            return RemoteApplication(
                bundleIdentifier: application.bundleIdentifier,
                name: application.name,
                isRunning: false,
                isActive: false,
                iconPNGBase64: application.iconPNGBase64,
                windowIDs: [],
                windowTitles: nil
            )
        }
    }

    /// Pure state transition (no environment) — unit-tested.
    static func reduce(status: Status, result: StreamTargetSwitchResultMessage, pendingName: String) -> Status {
        switch result.status {
        case .accepted:
            return .launching(name: pendingName)
        case .completed:
            return .streaming(target: result.resolvedTarget, name: pendingName)
        case .rejected, .failed:
            let reason = result.reason ?? "The application is unavailable."
            // A failure arriving while we are already streaming is the host's unsolicited
            // target-lost signal (window closed / app quit) — distinguish it from a launch failure.
            if case .streaming = status {
                return .targetLost(reason: reason)
            }
            return .failed(reason: reason)
        }
    }
}

#if SCREENSHOTS
extension AppStreamViewModel {
    /// Screenshot builds only: an app window "streaming" with no Mac connected.
    func showSample(name: String, size: CGSize) {
        status = .streaming(target: StreamTarget(kind: .window, identifier: "sample"), name: name)
        streamedWindow = StreamedWindow(windowID: "sample", pointWidth: size.width, pointHeight: size.height, scale: 2)
    }
}
#endif
