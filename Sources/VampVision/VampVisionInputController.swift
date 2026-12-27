import CoreGraphics
import Foundation
import SharedModels
import SharedProtocol
import SharedUtilities
import TransportWebRTC
import os

/// Geometry of the window currently being streamed, as reported by the host's
/// `StreamTargetSwitchResultMessage`. Input is mapped into this point-space.
struct VampVisionStreamGeometry: Equatable, Sendable {
    var windowID: String
    var pointWidth: Double
    var pointHeight: Double
    var scaleFactor: Double
}

/// Ordered, coalesced pointer/keyboard input for one spatial window.
///
/// Mirrors the iOS/Vamp Stream input path (`AppStreamInputController`): the
/// streamed window is represented as a synthetic single-display layout whose id
/// is the window id, so the host's `InputCoordinateTranslator` maps window-local
/// points into global desktop coordinates. Every path is gated by `isEnabled`;
/// when input is off this type never sends anything.
@MainActor
final class VampVisionInputController {
    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop.vision", category: "Input")

    private var webRTC: WebRTCSessionManager?
    private var sessionID: UUID?
    private var window: DisplayDescriptor?
    private var viewSize: DesktopSize = .zero
    private var interpreter: GestureInterpreter?

    private(set) var isEnabled = false
    private(set) var isDragLocked = false
    private var lastPointerViewPoint: DesktopPoint?

    private var sender: OrderedCommandSender<InputCommandMessage>?
    private var pendingMove: PointerMoveCommand?
    private var pendingScrollDX: Double = 0
    private var pendingScrollDY: Double = 0
    private var hasPendingScroll = false
    private var flushScheduled = false

    var onFailure: ((String) -> Void)?

    init(onFailure: ((String) -> Void)? = nil) {
        self.onFailure = onFailure
    }

    // MARK: - Session lifecycle

    func attach(sessionID: UUID, webRTC: WebRTCSessionManager) {
        self.sessionID = sessionID
        self.webRTC = webRTC
        self.sender = nil
        self.pendingMove = nil
        self.pendingScrollDX = 0
        self.pendingScrollDY = 0
        self.hasPendingScroll = false
        self.lastPointerViewPoint = nil
    }

    func detach() {
        releaseDragLock()
        flushPending()
        sender = nil
        sessionID = nil
        webRTC = nil
        window = nil
        interpreter = nil
        pendingMove = nil
        pendingScrollDX = 0
        pendingScrollDY = 0
        hasPendingScroll = false
        lastPointerViewPoint = nil
        isEnabled = false
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if !enabled {
            // Never leave a synthetic mouse button held on the Mac.
            releaseDragLock()
            flushPending()
            pendingMove = nil
            pendingScrollDX = 0
            pendingScrollDY = 0
            hasPendingScroll = false
        }
        isEnabled = enabled
    }

    // MARK: - Geometry

    /// Update the streamed window geometry. Nil clears the mapping and drops any
    /// coalesced motion that belonged to the old target.
    func setWindow(_ geometry: VampVisionStreamGeometry?) {
        guard let geometry,
              !geometry.windowID.isEmpty,
              geometry.pointWidth > 0,
              geometry.pointHeight > 0,
              geometry.scaleFactor.isFinite, geometry.scaleFactor > 0 else {
            if window != nil { flushPending() }
            window = nil
            interpreter = nil
            pendingMove = nil
            pendingScrollDX = 0
            pendingScrollDY = 0
            hasPendingScroll = false
            return
        }
        let scale = geometry.scaleFactor
        let descriptor = DisplayDescriptor(
            id: geometry.windowID,
            name: "Streamed Window",
            frame: DesktopRect(
                origin: DesktopPoint(x: 0, y: 0),
                size: DesktopSize(width: geometry.pointWidth, height: geometry.pointHeight)
            ),
            pixelSize: DesktopSize(
                width: geometry.pointWidth * scale,
                height: geometry.pointHeight * scale
            ),
            scaleFactor: scale,
            isPrimary: true,
            isActive: true
        )
        if window?.id != descriptor.id { flushPending() }
        window = descriptor
        rebuild()
    }

    func setViewSize(_ size: CGSize) {
        let desktopSize = DesktopSize(width: Double(size.width), height: Double(size.height))
        guard desktopSize != viewSize else { return }
        viewSize = desktopSize
        rebuild()
    }

    private func rebuild() {
        guard let window, viewSize.width > 0, viewSize.height > 0 else {
            interpreter = nil
            return
        }
        let mapper = ViewportCoordinateMapper(
            display: window,
            viewSize: viewSize,
            displayMode: .fitDisplay,
            interactionMode: .absolute
        )
        interpreter = GestureInterpreter(displayID: window.id, mapper: mapper)
    }

    // MARK: - Pointer gestures

    func click(at viewPoint: CGPoint) {
        guard isEnabled, let interpreter else { return }
        let point = DesktopPoint(x: Double(viewPoint.x), y: Double(viewPoint.y))
        lastPointerViewPoint = point
        guard let command = interpreter.tap(at: point) else { return }
        sendDiscrete(command)
    }

    func doubleClick(at viewPoint: CGPoint) {
        guard isEnabled, let interpreter else { return }
        let point = DesktopPoint(x: Double(viewPoint.x), y: Double(viewPoint.y))
        lastPointerViewPoint = point
        guard let command = interpreter.doubleTap(at: point) else { return }
        sendDiscrete(command)
    }

    func pointerMoved(at viewPoint: CGPoint) {
        guard isEnabled, let interpreter else { return }
        let point = DesktopPoint(x: Double(viewPoint.x), y: Double(viewPoint.y))
        lastPointerViewPoint = point
        route(interpreter.drag(translation: .zero, currentViewPoint: point))
    }

    func pointerEnded() {
        flushPending()
    }

    func rightClickAtLastPointer() {
        guard isEnabled, let interpreter else { return }
        guard let point = lastPointerViewPoint ?? centerViewPoint() else { return }
        lastPointerViewPoint = point
        guard let command = interpreter.twoFingerTap(at: point) else { return }
        sendDiscrete(command)
    }

    func toggleDragLockAtLastPointer() {
        guard isEnabled, let interpreter else { return }
        guard let point = lastPointerViewPoint ?? centerViewPoint() else { return }
        lastPointerViewPoint = point
        if isDragLocked {
            if let command = interpreter.dragLockEnd(at: point) { sendDiscrete(command) }
            isDragLocked = false
        } else {
            if let command = interpreter.dragLockBegin(at: point) { sendDiscrete(command) }
            isDragLocked = true
        }
    }

    func releaseDragLock() {
        guard isDragLocked else { return }
        let point = lastPointerViewPoint ?? centerViewPoint()
        if let point, let interpreter, let command = interpreter.dragLockEnd(at: point) {
            sendDiscrete(command)
        }
        isDragLocked = false
    }

    func scroll(deltaX: Double, deltaY: Double) {
        guard isEnabled, let interpreter else { return }
        route(interpreter.scroll(deltaX: deltaX, deltaY: deltaY))
    }

    func scrollByLines(_ lines: Double) {
        guard isEnabled, let interpreter else { return }
        let delta = lines * 48
        route(interpreter.scroll(deltaX: 0, deltaY: delta))
    }

    private func centerViewPoint() -> DesktopPoint? {
        guard let rect = interpreter?.mapper.fittedContentRect,
              rect.size.width > 0, rect.size.height > 0 else { return nil }
        return DesktopPoint(
            x: rect.origin.x + rect.size.width / 2,
            y: rect.origin.y + rect.size.height / 2
        )
    }

    // MARK: - Keyboard

    func sendText(_ text: String) {
        guard isEnabled, !text.isEmpty else { return }
        switch ComposedDraft.prepare(text) {
        case .empty:
            return
        case .emptyAfterStripping:
            onFailure?("Text contained only unsupported control characters and wasn’t sent.")
        case .ready(let steps, let stripped):
            for step in steps {
                if let chunk = step {
                    enqueue(.text(TextInputCommand(text: chunk)))
                } else {
                    enqueue(.key(KeyCommand(keyCode: 36, action: .down, modifiers: [])))
                    enqueue(.key(KeyCommand(keyCode: 36, action: .up, modifiers: [])))
                }
            }
            if stripped > 0 {
                onFailure?("Sent (\(stripped) unsupported control character\(stripped == 1 ? "" : "s") removed).")
            }
        }
    }

    func sendKeyPress(keyCode: UInt16, modifiers: KeyboardModifierFlags = []) {
        guard isEnabled else { return }
        enqueue(.key(KeyCommand(keyCode: keyCode, action: .down, modifiers: modifiers)))
        enqueue(.key(KeyCommand(keyCode: keyCode, action: .up, modifiers: modifiers)))
    }

    func sendKeyDown(keyCode: UInt16, modifiers: KeyboardModifierFlags = []) {
        guard isEnabled else { return }
        enqueue(.key(KeyCommand(keyCode: keyCode, action: .down, modifiers: modifiers)))
    }

    func sendKeyUp(keyCode: UInt16, modifiers: KeyboardModifierFlags = []) {
        guard isEnabled else { return }
        enqueue(.key(KeyCommand(keyCode: keyCode, action: .up, modifiers: modifiers)))
    }

    // MARK: - Ordered, coalesced send path

    private func route(_ command: InputCommand) {
        guard isEnabled else { return }
        switch command {
        case .pointerMove(let move):
            coalesceMove(move)
        case .scroll(let scroll):
            coalesceScroll(dx: scroll.deltaX, dy: scroll.deltaY)
        default:
            sendDiscrete(command)
        }
    }

    private func sendDiscrete(_ command: InputCommand) {
        flushPending()
        enqueue(command)
    }

    private func coalesceMove(_ command: PointerMoveCommand) {
        if command.isAbsolute {
            if pendingMove?.isAbsolute == false { flushPendingMove() }
            pendingMove = command
        } else if let pendingMove,
                  !pendingMove.isAbsolute,
                  pendingMove.displayID == command.displayID {
            self.pendingMove = PointerMoveCommand(
                location: DesktopPoint(
                    x: pendingMove.location.x + command.location.x,
                    y: pendingMove.location.y + command.location.y
                ),
                displayID: pendingMove.displayID,
                isAbsolute: false
            )
        } else {
            if pendingMove?.isAbsolute == true { flushPendingMove() }
            pendingMove = command
        }
        scheduleFlush()
    }

    private func coalesceScroll(dx: Double, dy: Double) {
        pendingScrollDX += dx
        pendingScrollDY += dy
        hasPendingScroll = true
        scheduleFlush()
    }

    private func flushPendingMove() {
        if let move = pendingMove {
            enqueue(.pointerMove(move))
            pendingMove = nil
        }
    }

    private func flushPendingScroll() {
        guard hasPendingScroll else { return }
        enqueue(.scroll(ScrollCommand(
            deltaX: pendingScrollDX,
            deltaY: pendingScrollDY,
            isPrecise: true
        )))
        pendingScrollDX = 0
        pendingScrollDY = 0
        hasPendingScroll = false
    }

    func flushPending() {
        flushPendingMove()
        flushPendingScroll()
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            // Cap motion envelopes at roughly 120 Hz; bursts coalesce instead of
            // sending one authenticated message per hover/drag sample.
            try? await Task.sleep(nanoseconds: 8_000_000)
            guard let self else { return }
            self.flushScheduled = false
            self.flushPending()
        }
    }

    private func enqueue(_ command: InputCommand) {
        guard isEnabled, let sessionID, let sender = ensureSender() else { return }
        sender.enqueue(InputCommandMessage(sessionID: sessionID, command: command))
    }

    private func ensureSender() -> OrderedCommandSender<InputCommandMessage>? {
        if let sender { return sender }
        guard let webRTC else { return nil }
        let created = OrderedCommandSender<InputCommandMessage>(
            send: { [weak webRTC] message in
                guard let webRTC else { throw WebRTCSessionError.dataChannelUnavailable }
                try await webRTC.sendInputCommand(message)
            },
            onFailure: { [weak self] reason in
                Task { @MainActor in
                    guard let self else { return }
                    self.sender = nil
                    self.pendingMove = nil
                    self.pendingScrollDX = 0
                    self.pendingScrollDY = 0
                    self.hasPendingScroll = false
                    self.onFailure?(reason)
                }
            }
        )
        sender = created
        return created
    }
}

/// ANSI US virtual key codes for printable characters, used so a latched
/// modifier (⌘C, ⇧Tab) can be sent as a real key combo rather than text.
enum VampVisionKeyCodes {
    static let characterKeyCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22,
        "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37,
        "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, " ": 49
    ]
}
