import AppKit
import ApplicationServices
import AVFoundation
import Combine
import CoreMedia
import SharedModels
import SharedUtilities
import SwiftUI

@MainActor
protocol MacRemoteInputHandling: AnyObject {
    var isEnabled: Bool { get set }
    func updateViewGeometry(size: CGSize, pixelScale: Double)
    func updateDisplayMode(_ displayMode: DisplayMappingEngine.DisplayMode)
    func containsRemoteContent(_ point: CGPoint) -> Bool
    func remoteContentRect(in viewSize: CGSize) -> CGRect?
    func pointerMoved(to viewPoint: CGPoint)
    func pointerButton(_ button: MouseButton, action: ButtonAction, at viewPoint: CGPoint)
    func scrolled(deltaX: Double, deltaY: Double, isPrecise: Bool)
    func keyEvent(_ event: NSEvent, action: KeyAction)
    func keyEvent(keyCode: UInt16, action: KeyAction, modifiers: KeyboardModifierFlags)
    func insertText(_ text: String)
}

extension MacRemoteInputHandling {
    func keyEvent(keyCode: UInt16, action: KeyAction, modifiers: KeyboardModifierFlags) {}
    func insertText(_ text: String) {}
}

/// Opt-in Website-edition `CGEventTap` that forwards macOS-reserved system shortcuts
/// (`⌘Tab`, `⌘Space`, `⌃←`, `⌃→`) to the active remote stream while the stream view owns
/// keyboard focus. Pressing `⌃⌥Esc` immediately disengages capture and releases held keys.
@MainActor
final class MacSystemShortcutTap {
    static let shared = MacSystemShortcutTap()

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private weak var targetView: RemoteStreamNSView?
    private var isEnabledPredicate: (() -> Bool)?
    private var onDisengaged: (() -> Void)?
    private(set) var isRunning = false

    /// Checks whether Accessibility permission is currently granted without prompting.
    static var hasAccessibilityPermission: Bool {
        guard MacDistributionPolicy.allowsRemoteChanges else { return false }
        return AXIsProcessTrusted()
    }

    /// Prompts for Accessibility permission (Website edition only).
    static func requestAccessibilityPermission() -> Bool {
        guard MacDistributionPolicy.allowsRemoteChanges else { return false }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    func start(
        for view: RemoteStreamNSView,
        isEnabled: @escaping () -> Bool,
        onDisengaged: @escaping () -> Void = {}
    ) -> Bool {
        guard MacDistributionPolicy.allowsRemoteChanges else { return false }
        stop()
        guard Self.hasAccessibilityPermission else { return false }

        targetView = view
        isEnabledPredicate = isEnabled
        self.onDisengaged = onDisengaged

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let tapOwner = Unmanaged<MacSystemShortcutTap>.fromOpaque(refcon).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let machPort = tapOwner.eventTap {
                        CGEvent.tapEnable(tap: machPort, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                let consumed = MainActor.assumeIsolated {
                    tapOwner.handleEvent(type: type, cgEvent: event)
                }
                return consumed ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            targetView = nil
            isEnabledPredicate = nil
            self.onDisengaged = nil
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
        isRunning = true
        return true
    }

    func stop() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
            self.eventTap = nil
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            self.runLoopSource = nil
        }
        targetView?.releaseAllHeldInputFromShortcutTap()
        targetView = nil
        isEnabledPredicate = nil
        onDisengaged = nil
        isRunning = false
    }

    private func handleEvent(type: CGEventType, cgEvent: CGEvent) -> Bool {
        guard isRunning,
              let view = targetView,
              let window = view.window,
              isEnabledPredicate?() == true,
              window.isKeyWindow,
              window.firstResponder === view,
              window.attachedSheet == nil,
              NSApp.isActive else {
            return false
        }

        let keyCode = UInt16(cgEvent.getIntegerValueField(.keyboardEventKeycode))
        let flags = cgEvent.flags

        // Emergency release chord: ⌃⌥Esc disengages the event tap and releases held input.
        if type == .keyDown, keyCode == 53,
           flags.contains(.maskControl), flags.contains(.maskAlternate) {
            let notify = onDisengaged
            stop()
            notify?()
            return true
        }

        let isCmdTab = keyCode == 48 && flags.contains(.maskCommand)
        let isCmdSpace = keyCode == 49 && flags.contains(.maskCommand)
        let isCtrlLeft = keyCode == 123 && flags.contains(.maskControl)
        let isCtrlRight = keyCode == 124 && flags.contains(.maskControl)

        guard isCmdTab || isCmdSpace || isCtrlLeft || isCtrlRight else { return false }

        var modifiers: KeyboardModifierFlags = []
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskSecondaryFn) { modifiers.insert(.function) }

        let action: KeyAction = (type == .keyDown) ? .down : .up
        view.input?.keyEvent(keyCode: keyCode, action: action, modifiers: modifiers)
        return true
    }
}

extension MacRemoteInputController: MacRemoteInputHandling {
    func containsRemoteContent(_ point: CGPoint) -> Bool {
        mapper?.viewToDisplayLocal(DesktopPoint(x: point.x, y: point.y)) != nil
    }

    func remoteContentRect(in viewSize: CGSize) -> CGRect? {
        guard let rect = mapper?.fittedContentRect else { return nil }
        return CGRect(
            x: rect.origin.x,
            y: rect.origin.y,
            width: rect.size.width,
            height: rect.size.height)
    }

    func keyEvent(_ event: NSEvent, action: KeyAction) {
        keyEvent(
            keyCode: event.keyCode,
            action: action,
            modifiers: Self.modifierFlags(from: event.modifierFlags))
    }
}

/// SwiftUI wrapper around the AppKit streaming surface: renders decoded frames
/// into an `AVSampleBufferDisplayLayer` and captures mouse/keyboard input.
struct MacVideoStreamView: NSViewRepresentable {
    let renderer: VideoRendererViewModel
    let input: any MacRemoteInputHandling
    var isInputEnabled: Bool
    var usesLocalCursor: Bool
    var displayMode: DisplayMappingEngine.DisplayMode = .fitDisplay
    var onKeyboardFocusChange: (Bool) -> Void = { _ in }
    var keepsDisplayShortcutsLocal = true
    var systemShortcutCaptureEnabled = false
    var onSystemShortcutCaptureDisengaged: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> RemoteStreamNSView {
        let view = RemoteStreamNSView()
        view.keepsDisplayShortcutsLocal = keepsDisplayShortcutsLocal
        view.onKeyboardFocusChange = onKeyboardFocusChange
        view.onSystemShortcutCaptureDisengaged = onSystemShortcutCaptureDisengaged
        view.input = input
        view.isInputEnabled = isInputEnabled
        view.usesLocalCursor = usesLocalCursor
        view.displayMode = displayMode
        view.systemShortcutCaptureEnabled = systemShortcutCaptureEnabled
        input.isEnabled = isInputEnabled
        input.updateDisplayMode(displayMode)
        syncRendererSubscription(renderer, in: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ nsView: RemoteStreamNSView, context: Context) {
        nsView.keepsDisplayShortcutsLocal = keepsDisplayShortcutsLocal
        nsView.onKeyboardFocusChange = onKeyboardFocusChange
        nsView.onSystemShortcutCaptureDisengaged = onSystemShortcutCaptureDisengaged
        nsView.isInputEnabled = isInputEnabled
        nsView.usesLocalCursor = usesLocalCursor
        nsView.displayMode = displayMode
        nsView.systemShortcutCaptureEnabled = systemShortcutCaptureEnabled
        // Keep the controller's own gate in sync so any coalesced send path is
        // also suppressed in view-only mode, not just the event handlers.
        input.isEnabled = isInputEnabled
        input.updateDisplayMode(displayMode)
        syncRendererSubscription(renderer, in: nsView, coordinator: context.coordinator)
    }

    private func syncRendererSubscription(_ renderer: VideoRendererViewModel, in view: RemoteStreamNSView, coordinator: Coordinator) {
        let id = ObjectIdentifier(renderer)
        guard coordinator.subscribedRendererID != id else { return }
        coordinator.cancellable?.cancel()
        coordinator.subscribedRendererID = id
        coordinator.cancellable = renderer.framePublisher
            .sink { [weak view] buffer in view?.display(pixelBuffer: buffer) }
        // Draw the latest decoded frame immediately so switching focus between displays
        // never leaves the surface black until motion or a fresh IDR.
        view.display(pixelBuffer: renderer.latestPixelBuffer)
        view.refreshActualSizeLayout()
    }

    static func dismantleNSView(_ nsView: RemoteStreamNSView, coordinator: Coordinator) {
        coordinator.cancellable?.cancel()
        coordinator.cancellable = nil
        coordinator.subscribedRendererID = nil
        nsView.stopInputCapture()
        nsView.isInputEnabled = false
        nsView.input?.isEnabled = false
        nsView.setLocalCursorHidden(false)
        nsView.display(pixelBuffer: nil)
    }

    final class Coordinator {
        var cancellable: AnyCancellable?
        var subscribedRendererID: ObjectIdentifier?
    }
}

/// Layer-backed NSView whose backing layer is an `AVSampleBufferDisplayLayer`
/// (zero-copy GPU presentation of decoded frames). Also the first responder for
/// the session: every local mouse/keyboard event over the video is translated
/// into a remote input command.
final class RemoteStreamNSView: NSView, NSTextInputClient {

    var input: (any MacRemoteInputHandling)?
    var isInputEnabled = true {
        willSet {
            if !newValue { releaseAllHeldInput(); setLocalCursorHidden(false) }
        }
        didSet {
            reportKeyboardFocus()
            reconcileSystemShortcutTap()
        }
    }
    var onKeyboardFocusChange: (Bool) -> Void = { _ in }
    var onSystemShortcutCaptureDisengaged: () -> Void = {}
    var keepsDisplayShortcutsLocal = true
    var systemShortcutCaptureEnabled = false {
        didSet {
            guard oldValue != systemShortcutCaptureEnabled else { return }
            reconcileSystemShortcutTap()
        }
    }
    private var reportedKeyboardFocus = false
    /// Modifier key codes the host currently has down. On focus loss or sheet open,
    /// we send synthetic `.up` events with the *released* flag cleared so the host never
    /// sees a stale "flag still pressed" state.
    private var heldModifierCodes: Set<UInt16> = []
    /// Mouse buttons sent `.down` to the host that have not yet sent `.up`. Released on
    /// focus loss, sheet open, input disable, or app termination so a missed `mouseUp`
    /// never leaves a button stuck down in the host's HID state.
    private var heldMouseButtons: [MouseButton] = []
    private var lastPointerPoint: CGPoint?

    /// IME / dead-key composition buffer managed via `NSTextInputClient`.
    private var markedTextStorage = NSMutableAttributedString()
    private var markedRangeStorage = NSRange(location: NSNotFound, length: 0)
    private var selectedRangeStorage = NSRange(location: 0, length: 0)
    private var pendingIMEHandled = false

    private func currentSyntheticModifiers(excluding keyCode: UInt16) -> KeyboardModifierFlags {
        var result: KeyboardModifierFlags = []
        for code in heldModifierCodes where code != keyCode {
            switch code {
            case 54, 55: result.insert(.command)
            case 56, 60: result.insert(.shift)
            case 58, 61: result.insert(.option)
            case 59, 62: result.insert(.control)
            case 63: result.insert(.function)
            default: break
            }
        }
        return result
    }

    private func releaseHeldModifiers() {
        let held = Array(heldModifierCodes)
        heldModifierCodes.removeAll()
        for code in held {
            // Pass the remaining modifier flags WITHOUT the released key's own flag.
            let remaining = currentSyntheticModifiers(excluding: code)
            input?.keyEvent(keyCode: code, action: .up, modifiers: remaining)
        }
    }

    func releaseHeldButtons() {
        controlClickIsDown = false
        suppressNextUpForButton.removeAll()
        let held = heldMouseButtons
        heldMouseButtons.removeAll()
        guard !held.isEmpty else { return }
        let releasePoint = lastPointerPoint ?? CGPoint(x: bounds.midX, y: bounds.midY)
        for button in held.reversed() {
            input?.pointerButton(button, action: .up, at: releasePoint)
        }
    }

    private func releaseAllHeldInput() {
        unmarkText()
        arrowKeyMonitor.releasePressedKeys()
        releaseHeldButtons()
        releaseHeldModifiers()
    }

    func releaseAllHeldInputFromShortcutTap() {
        releaseAllHeldInput()
    }

    private func reconcileSystemShortcutTap() {
        guard MacDistributionPolicy.allowsRemoteChanges,
              systemShortcutCaptureEnabled,
              isInputEnabled,
              window?.isKeyWindow == true,
              window?.attachedSheet == nil else {
            if MacSystemShortcutTap.shared.isRunning {
                MacSystemShortcutTap.shared.stop()
            }
            return
        }
        if !MacSystemShortcutTap.shared.isRunning {
            let started = MacSystemShortcutTap.shared.start(
                for: self,
                isEnabled: { [weak self] in
                    self?.isInputEnabled == true && self?.systemShortcutCaptureEnabled == true
                },
                onDisengaged: { [weak self] in
                    self?.onSystemShortcutCaptureDisengaged()
                }
            )
            if !started {
                onSystemShortcutCaptureDisengaged()
            }
        }
    }
    private var focusObservers: [NSObjectProtocol] = []
    private let arrowKeyMonitor = RemoteArrowKeyMonitor()
    var usesLocalCursor = false {
        didSet {
            if usesLocalCursor { setLocalCursorHidden(false) }
        }
    }
    var displayMode: DisplayMappingEngine.DisplayMode = .fitDisplay {
        didSet { updateVideoGravity() }
    }

    private var displayLayer = AVSampleBufferDisplayLayer()
    private var formatDescription: CMVideoFormatDescription?
    /// The layer frame last applied in `layoutDisplayLayer`, so per-frame refreshes
    /// (see `refreshActualSizeLayout`) can no-op without touching the layer tree.
    private var lastAppliedLayerFrame: NSRect?
    private var trackingArea: NSTrackingArea?
    /// Set when a double-click was forwarded as `.doubleClick` so the matching
    /// local mouse-up isn't also forwarded (the host posts the full pair itself).
    private var suppressNextUpForButton: Set<MouseButton> = []
    /// AppKit no longer consistently promotes Control-primary click into a secondary event.
    /// Track the translated pair explicitly so down/up can never split across buttons.
    private var controlClickIsDown = false
    /// Whether the local cursor is currently hidden over the stream content.
    /// `NSCursor.hide()`/`unhide()` are counter-balanced app-wide, so every
    /// hide must be matched by exactly one unhide.
    private var isLocalCursorHidden = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        displayLayer.videoGravity = .resizeAspect
        VideoLayerPresenter.configureControlTimebase(for: displayLayer)
        layer?.addSublayer(displayLayer)
        updateVideoGravity()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func updateVideoGravity() {
        switch displayMode {
        case .fillScreen:
            displayLayer.videoGravity = .resizeAspectFill
        case .fitDisplay, .actualSize:
            displayLayer.videoGravity = .resizeAspect
        }
        layoutDisplayLayer()
    }

    /// Top-left origin so view coordinates match the shared coordinate mapper.
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { isInputEnabled }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - Geometry

    override func layout() {
        super.layout()
        notifyGeometry()
        layoutDisplayLayer()
    }

    /// Positions the video layer for the current display mode. In `.actualSize`
    /// the layer is pinned to the mapper's 1:1 content rect so the rendered
    /// pixels and the input mapping always agree (the source of the
    /// offset/double-cursor bug); other modes fill the view bounds.
    private func layoutDisplayLayer() {
        let target: NSRect
        if displayMode == .actualSize, let rect = input?.remoteContentRect(in: bounds.size) {
            target = NSRect(
                x: rect.origin.x,
                y: rect.origin.y,
                width: rect.size.width,
                height: rect.size.height
            )
        } else {
            target = bounds
        }
        guard target != lastAppliedLayerFrame || displayLayer.frame != target else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        displayLayer.frame = target
        lastAppliedLayerFrame = target
    }

    /// The pinned 1:1 rect depends on the mapped stream size, which can change
    /// without any layout pass — a mid-session quality change reconfigures the
    /// encoder and the next frames arrive at different dimensions. Refresh on
    /// frame arrival (cheap: the guard in `layoutDisplayLayer` no-ops when the
    /// rect is unchanged) so the picture and the input mapping never drift.
    func refreshActualSizeLayout() {
        guard displayMode == .actualSize else { return }
        layoutDisplayLayer()
    }

    /// Keep the video layer at the window's own backing scale, so frames are not resampled on
    /// Retina screens. Explicitly set because the layer is a sublayer, not the view's backing layer.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        displayLayer.contentsScale = window?.backingScaleFactor ?? 2
        notifyGeometry()
        refreshActualSizeLayout()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        displayLayer.contentsScale = window?.backingScaleFactor ?? displayLayer.contentsScale
        notifyGeometry()
        window?.makeFirstResponder(self)
        if let window {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                         NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification] {
                focusObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if name == NSWindow.willBeginSheetNotification {
                            self.releaseAllHeldInput()
                            self.setLocalCursorHidden(false)
                            self.reportKeyboardFocus(focused: false)
                        } else if name == NSWindow.didEndSheetNotification {
                            // Do not steal focus unconditionally when a sheet closes if the user
                            // is already focused on another control (e.g. a toolbar text field).
                            if self.isInputEnabled, self.window?.isKeyWindow == true,
                               let currentResponder = self.window?.firstResponder,
                               currentResponder === self.window {
                                self.window?.makeFirstResponder(self)
                            }
                            self.reportKeyboardFocus()
                            self.reconcileSystemShortcutTap()
                        } else {
                            if name == NSWindow.didResignKeyNotification {
                                self.releaseAllHeldInput()
                                self.setLocalCursorHidden(false)
                            }
                            self.reportKeyboardFocus()
                            self.reconcileSystemShortcutTap()
                        }
                    }
                })
            }
            for appName in [NSApplication.didResignActiveNotification, NSApplication.willTerminateNotification] {
                focusObservers.append(NotificationCenter.default.addObserver(forName: appName, object: NSApp, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.releaseAllHeldInput()
                        self.setLocalCursorHidden(false)
                        self.reportKeyboardFocus(focused: false)
                    }
                })
            }
            arrowKeyMonitor.start(for: self, isEnabled: { [weak self] in
                self?.isInputEnabled == true
            }, send: { [weak self] event, action in
                self?.input?.keyEvent(event, action: action)
            })
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { reportKeyboardFocus(focused: isInputEnabled && window?.isKeyWindow == true && window?.attachedSheet == nil) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        releaseAllHeldInput()
        reportKeyboardFocus(focused: false)
        return super.resignFirstResponder()
    }

    private func reportKeyboardFocus(focused: Bool? = nil) {
        let value = focused ?? (isInputEnabled && window?.isKeyWindow == true
            && window?.firstResponder === self && window?.attachedSheet == nil)
        guard reportedKeyboardFocus != value else { return }
        reportedKeyboardFocus = value
        // Never mutate SwiftUI state synchronously from updateNSView.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.reportedKeyboardFocus == value else { return }
            self.onKeyboardFocusChange(value)
        }
    }

    func stopInputCapture() {
        releaseAllHeldInput()
        if MacSystemShortcutTap.shared.isRunning {
            MacSystemShortcutTap.shared.stop()
        }
        arrowKeyMonitor.stop()
        focusObservers.forEach(NotificationCenter.default.removeObserver)
        focusObservers.removeAll()
        setLocalCursorHidden(false)
        reportKeyboardFocus(focused: false)
    }

    private func notifyGeometry() {
        input?.updateViewGeometry(
            size: bounds.size,
            pixelScale: Double(window?.backingScaleFactor ?? 2)
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Rendering

    func display(pixelBuffer: CVPixelBuffer?) {
        guard let pixelBuffer else {
            VideoLayerPresenter.clear(displayLayer)
            formatDescription = nil
            return
        }

        if displayMode == .actualSize { refreshActualSizeLayout() }
        VideoLayerPresenter.present(pixelBuffer, in: displayLayer, formatDescription: &formatDescription)
    }

    // MARK: - Mouse

    private func viewPoint(for event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stopInputCapture()
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            setLocalCursorHidden(false)
        }
    }

    /// Balanced hide/unhide of the local cursor. Hidden while it tracks over
    /// stream content so only the remote (host) cursor is visible — no
    /// doubled/offset pointers.
    func setLocalCursorHidden(_ hidden: Bool) {
        guard hidden != isLocalCursorHidden else { return }
        isLocalCursorHidden = hidden
        if hidden {
            NSCursor.hide()
        } else {
            NSCursor.unhide()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let point = viewPoint(for: event)
        guard isInputEnabled else {
            setLocalCursorHidden(false)
            return
        }
        input?.pointerMoved(to: point)
        let insideContent = input?.containsRemoteContent(point) == true
        setLocalCursorHidden(!usesLocalCursor && insideContent)
    }

    override func mouseExited(with event: NSEvent) {
        setLocalCursorHidden(false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isInputEnabled else {
            setLocalCursorHidden(false)
            return
        }
        let point = viewPoint(for: event)
        input?.pointerMoved(to: point)
        let insideContent = input?.containsRemoteContent(point) == true
        setLocalCursorHidden(!usesLocalCursor && insideContent)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard isInputEnabled else {
            setLocalCursorHidden(false)
            return
        }
        let point = viewPoint(for: event)
        input?.pointerMoved(to: point)
        let insideContent = input?.containsRemoteContent(point) == true
        setLocalCursorHidden(!usesLocalCursor && insideContent)
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard isInputEnabled else {
            setLocalCursorHidden(false)
            return
        }
        let point = viewPoint(for: event)
        input?.pointerMoved(to: point)
        let insideContent = input?.containsRemoteContent(point) == true
        setLocalCursorHidden(!usesLocalCursor && insideContent)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let translated = RemotePrimaryClickTranslation.button(
            controlPressed: event.modifierFlags.contains(.control))
        if translated == .right {
            controlClickIsDown = true
        }
        handleButton(translated, isDown: true, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        if controlClickIsDown {
            controlClickIsDown = false
            handleButton(.right, isDown: false, event: event)
        } else {
            handleButton(.left, isDown: false, event: event)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        handleButton(.right, isDown: true, event: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        handleButton(.right, isDown: false, event: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        handleButton(.middle, isDown: true, event: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        handleButton(.middle, isDown: false, event: event)
    }

    private func handleButton(_ button: MouseButton, isDown: Bool, event: NSEvent) {
        let point = viewPoint(for: event)
        lastPointerPoint = point
        if isDown {
            guard isInputEnabled else { return }
            if event.clickCount == 2 {
                // The host posts the complete double-click pair (clickState 2);
                // swallow the local mouse-up that follows.
                heldMouseButtons.removeAll { $0 == button }
                suppressNextUpForButton.insert(button)
                input?.pointerButton(button, action: .doubleClick, at: point)
            } else {
                // A fresh press clears any stale double-click suppression so a missed
                // prior mouse-up can never swallow this press's release.
                suppressNextUpForButton.remove(button)
                heldMouseButtons.removeAll { $0 == button }
                heldMouseButtons.append(button)
                input?.pointerButton(button, action: .down, at: point)
            }
        } else {
            if suppressNextUpForButton.remove(button) != nil { return }
            let wasHeld = heldMouseButtons.contains(button)
            heldMouseButtons.removeAll { $0 == button }
            guard isInputEnabled || wasHeld else { return }
            input?.pointerButton(button, action: .up, at: point)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard isInputEnabled else { return }
        input?.scrolled(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            isPrecise: event.hasPreciseScrollingDeltas
        )
    }

    // MARK: - Keyboard & IME (`NSTextInputClient`)

    override func keyDown(with event: NSEvent) {
        guard isInputEnabled else { return }
        // Use AppKit's text input system for IME, dead keys, and international layouts when
        // no Command/Control shortcut modifier is active. Shortcuts and non-text navigation
        // keys fall straight through to raw virtual key codes.
        let shortcutMods = event.modifierFlags.intersection([.command, .control])
        if shortcutMods.isEmpty && !Self.isNonTextKeyCode(event.keyCode) {
            pendingIMEHandled = false
            interpretKeyEvents([event])
            if pendingIMEHandled || hasMarkedText() {
                return
            }
        }
        // No super: avoids the system beep for "unhandled" keys.
        input?.keyEvent(event, action: .down)
    }

    override func keyUp(with event: NSEvent) {
        guard isInputEnabled else { return }
        let shortcutMods = event.modifierFlags.intersection([.command, .control])
        if shortcutMods.isEmpty && hasMarkedText() {
            return
        }
        input?.keyEvent(event, action: .up)
    }

    private static func isNonTextKeyCode(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 36, 48, 51, 53, 71, 76, 96...101, 103, 105, 107, 109, 111, 113...126:
            return true
        default:
            return false
        }
    }

    // MARK: NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let s = string as? String {
            text = s
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            return
        }
        markedTextStorage = NSMutableAttributedString()
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = NSRange(location: 0, length: 0)
        guard isInputEnabled, !text.isEmpty else { return }
        pendingIMEHandled = true
        input?.insertText(text)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attr = string as? NSAttributedString {
            markedTextStorage = NSMutableAttributedString(attributedString: attr)
        } else if let s = string as? String {
            markedTextStorage = NSMutableAttributedString(string: s)
        } else {
            markedTextStorage = NSMutableAttributedString()
        }
        markedRangeStorage = markedTextStorage.length > 0
            ? NSRange(location: 0, length: markedTextStorage.length)
            : NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = selectedRange
        pendingIMEHandled = true
    }

    func unmarkText() {
        markedTextStorage = NSMutableAttributedString()
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = NSRange(location: 0, length: 0)
    }

    func selectedRange() -> NSRange { selectedRangeStorage }
    func markedRange() -> NSRange { markedRangeStorage }
    func hasMarkedText() -> Bool { markedTextStorage.length > 0 }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .underlineColor, .backgroundColor]
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        let localPoint = lastPointerPoint ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let rectInView = NSRect(x: localPoint.x, y: localPoint.y, width: 1, height: 18)
        let rectInWindow = convert(rectInView, to: nil)
        return window.convertToScreen(rectInWindow)
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    override func doCommand(by selector: Selector) {
        // Leave unhandled so `keyDown` forwards raw virtual key codes to the host.
        pendingIMEHandled = false
    }

    /// Forward Cmd-shortcuts to the host (Cmd+C/V, Cmd+Tab won't get here, but
    /// app-level equivalents do) except the ones this app binds in its own menus
    /// — see `RemoteKeyEquivalentPolicy`. ⌘W is deliberately not reserved: in a
    /// session it should close a window on the *remote* Mac.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isInputEnabled, event.type == .keyDown,
              window?.isKeyWindow == true, window?.firstResponder === self,
              window?.attachedSheet == nil else { return false }
        guard event.modifierFlags.contains(.command) else { return false }
        if RemoteKeyEquivalentPolicy.staysLocal(
            characters: event.charactersIgnoringModifiers ?? "",
            modifiers: event.modifierFlags,
            keepsDisplayShortcutsLocal: keepsDisplayShortcutsLocal
        ) {
            return false
        }
        // Cmd-shortcuts don't generate a matching keyUp through this path, so send
        // the full down/up pair here — otherwise the key sticks down on the host.
        input?.keyEvent(event, action: .down)
        input?.keyEvent(event, action: .up)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        guard let flag = Self.modifierFlag(forKeyCode: event.keyCode) else { return }
        let isDown = event.modifierFlags.contains(flag)
        if isDown {
            guard isInputEnabled else { return }
            heldModifierCodes.insert(event.keyCode)
            input?.keyEvent(event, action: .down)
        } else {
            let wasHeld = heldModifierCodes.remove(event.keyCode) != nil
            guard isInputEnabled || wasHeld else { return }
            let mods = MacRemoteInputController.modifierFlags(from: event.modifierFlags)
            input?.keyEvent(keyCode: event.keyCode, action: .up, modifiers: mods)
        }
    }

    private static func modifierFlag(forKeyCode keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch keyCode {
        case 54, 55: return .command
        case 56, 60: return .shift
        case 58, 61: return .option
        case 59, 62: return .control
        case 63: return .function
        default: return nil
        }
    }
}
