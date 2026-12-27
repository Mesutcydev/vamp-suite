import Foundation
import SharedModels
import os

/// Host-side input injection service that validates accessibility permission,
/// translates coordinates using the display layout, and dispatches commands
/// through the platform input bridge.
///
/// Does **not** validate session state — that responsibility belongs to
/// the `HostInputCommandRouter` in the HostApp layer.
public final class HostInputInjectionService: InputInjectionServiceProtocol, @unchecked Sendable {
    private let bridge: any PlatformInputBridge
    private let accessibilityChecker: () -> Bool
    private let layoutProvider: () async throws -> DisplayLayout
    private let confinesPointerToLayout: () -> Bool
    private let logger = Logger(subsystem: "com.remotedesktop.input", category: "InjectionService")

    /// - Parameter confinesPointerToLayout: true while a single window is the stream target, so a
    ///   pointer command can never leave that window's frame.
    public init(
        bridge: any PlatformInputBridge,
        accessibilityChecker: @escaping () -> Bool,
        layoutProvider: @escaping () async throws -> DisplayLayout,
        confinesPointerToLayout: @escaping () -> Bool = { false }
    ) {
        self.bridge = bridge
        self.accessibilityChecker = accessibilityChecker
        self.layoutProvider = layoutProvider
        self.confinesPointerToLayout = confinesPointerToLayout
    }

    // MARK: - InputInjectionServiceProtocol

    public func inject(_ command: InputCommand) async throws {
        try Task.checkCancellation()
        guard accessibilityChecker() else {
            logger.warning("Input rejected: accessibility not granted")
            throw InputInjectionError.accessibilityNotGranted
        }

        // Text and key events carry no screen coordinates, so they don't need the display
        // layout. Skipping it matters at the login window: the layout query can throw or stall
        // there, and that must not abort a remote-unlock password keystroke. Inject directly —
        // translateToGlobal passes .text/.key through unchanged anyway.
        switch command {
        case .text, .key:
            try executeCommand(command)
            return
        default:
            break
        }

        let layout = try await layoutProvider()
        try Task.checkCancellation()

        switch InputCoordinateTranslator.translateToGlobal(command, layout: layout) {
        case .success(let translated):
            let confinement: DesktopRect?
            if confinesPointerToLayout() {
                confinement = layout.virtualBounds
            } else if case .pointerMove(let move) = command, !move.isAbsolute {
                confinement = layout.display(withID: move.displayID)?.frame
            } else if case .pointerButton(let btn) = command, btn.location == nil, let displayID = btn.displayID {
                confinement = layout.display(withID: displayID)?.frame
            } else {
                confinement = nil
            }
            let confined = confinement.map { InputCoordinateTranslator.clamp(translated, to: $0) } ?? translated
            try executeCommand(confined, confinedTo: confinement)
        case .failure(let error):
            logger.warning("Coordinate translation failed: \(error.localizedDescription)")
            throw error
        }
    }

    public func releaseHeldKeys() { bridge.releaseHeldKeys() }

    public func releaseHeldPointerButton() {
        bridge.releaseHeldPointerButton()
    }

    public func perform(_ shortcut: ShortcutCommand) async throws {
        guard accessibilityChecker() else {
            logger.warning("Shortcut rejected: accessibility not granted")
            throw InputInjectionError.accessibilityNotGranted
        }

        if shortcut.action == .sleepMac {
            try triggerHostSleep()
            return
        }

        let (keyCode, baseModifiers) = shortcutKeyMapping(shortcut.action)
        let combinedModifiers = KeyboardModifierFlags(
            rawValue: baseModifiers.rawValue | shortcut.modifiers.rawValue
        )

        try bridge.postKeyEvent(keyCode: keyCode, action: .down, modifiers: combinedModifiers)
        do {
            try bridge.postKeyEvent(keyCode: keyCode, action: .up, modifiers: combinedModifiers)
        } catch {
            try? bridge.postKeyEvent(keyCode: keyCode, action: .up, modifiers: [])
            bridge.releaseHeldKeys()
            throw error
        }
    }

    private func triggerHostSleep() throws {
        #if os(macOS)
        guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil else {
            throw InputInjectionError.invalidCommand("Sleep is unavailable in sandboxed Store builds")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["sleepnow"]
        try process.run()
        #else
        throw InputInjectionError.invalidCommand("Sleep is only supported on macOS")
        #endif
    }

    // MARK: - Command Execution

    private func executeCommand(_ command: InputCommand, confinedTo confinement: DesktopRect? = nil) throws {
        switch command {
        case .pointerMove(let move):
            if move.isAbsolute {
                try bridge.postMouseMove(to: move.location)
            } else {
                try bridge.postMouseMoveRelative(deltaX: move.location.x, deltaY: move.location.y, confinedTo: confinement)
            }

        case .pointerButton(let btn):
            try bridge.postMouseButton(btn.button, action: btn.action, at: btn.location, confinedTo: confinement)

        case .scroll(let scroll):
            try bridge.postScroll(deltaX: scroll.deltaX, deltaY: scroll.deltaY, isPrecise: scroll.isPrecise)

        case .key(let key):
            try bridge.postKeyEvent(keyCode: key.keyCode, action: key.action, modifiers: key.modifiers)

        case .text(let text):
            guard !text.text.isEmpty else {
                throw InputInjectionError.invalidCommand("Empty text input")
            }
            try bridge.postTextInput(text.text)
        }
    }

    // MARK: - Shortcut Key Mapping

    /// Maps a `ShortcutAction` to a virtual key code and base modifier flags.
    /// Virtual key codes follow the macOS ANSI keyboard layout.
    private func shortcutKeyMapping(_ action: ShortcutAction) -> (keyCode: UInt16, modifiers: KeyboardModifierFlags) {
        switch action {
        case .copy:        return (8,   .command)                 // Cmd+C
        case .paste:       return (9,   .command)                 // Cmd+V
        case .cut:         return (7,   .command)                 // Cmd+X
        case .undo:        return (6,   .command)                 // Cmd+Z
        case .redo:        return (6,   [.command, .shift])       // Cmd+Shift+Z
        case .spotlight:   return (49,  .command)                 // Cmd+Space
        case .appSwitcher: return (48,  .command)                 // Cmd+Tab
        case .showDesktop:    return (103, [])                       // F11
        case .lockScreen:     return (12,  [.command, .control])     // Cmd+Ctrl+Q
        case .missionControl: return (126, [.control])               // Ctrl+Up
        case .appExpose:      return (125, [.control])               // Ctrl+Down
        case .spaceLeft:      return (123, [.control])               // Ctrl+Left
        case .spaceRight:     return (124, [.control])               // Ctrl+Right
        case .sleepMac:       return (12,  [.command, .control])     // Handled via pmset sleepnow
        }
    }
}
